#!/bin/bash
# colabfold-exec.sh — run a command from a colabfold toolchain rootfs with the rootfs's
# own dynamic loader, without a container runtime.
#
# Why this is needed
# ------------------
# Some HPC sites disable unprivileged user namespaces (`user.max_user_namespaces=0`), and
# then `singularity exec` / `apptainer exec` / rootless containers cannot start at all:
# not even a root-mapped namespace is available. A rootfs is still just a directory
# though, so the portable way to use it there is to start the rootfs's loader directly:
#
#     <rootfs>/lib64/ld-linux-x86-64.so.2 --library-path <dirs> <rootfs>/usr/bin/bash
#
# One process started that way runs on the rootfs's libc. Its children do not: anything
# started by plain exec is loaded by the loader named in its PT_INTERP, which is the
# *host's* /lib64/ld-linux-x86-64.so.2. On a host with an older glibc, a compiler driver
# starting cc1 therefore dies with "GLIBC_2.3x not found". That is what the image's
# cc-relay stubs are for; this script only has to point the loader at the rootfs and put
# the stubs first on PATH.
#
# What is deliberately NOT done here
# ----------------------------------
# * The rootfs's /usr/bin is not put on PATH. Utilities like sha256sum/sed/sort must keep
#   coming from the host: a rootfs binary invoked by plain exec would be loaded by the
#   host loader and crash, and build scripts call those utilities constantly. Only the
#   relay directory and the CUDA directory go on PATH — both are stubs, not binaries.
# * LD_LIBRARY_PATH is not exported. It would apply to *every* child, including host
#   programs (the driver query, curl, gzip), which must keep the host's libc. Programs
#   from the rootfs get their libraries from the loader's --library-path instead.
#
# Usage
# -----
#   COLABFOLD_SANDBOX=/path/to/rootfs ./colabfold-exec.sh bash
#   COLABFOLD_SANDBOX=/path/to/rootfs ./colabfold-exec.sh nvcc --version
#   COLABFOLD_SANDBOX=/path/to/rootfs ./colabfold-exec.sh bash build.sh af2 --archs="70"
#   COLABFOLD_SANDBOX=/path/to/rootfs ./colabfold-exec.sh ./cf-af2 --a3m=... --out=a.pdb
#   COLABFOLD_SANDBOX=/path/to/rootfs ./colabfold-exec.sh info
#
# A command containing a slash is a path to a binary that may live outside the rootfs
# (a freshly built cf-af2, say); it is started through the rootfs loader, which is the
# point of this script.
#
# Environment
#   COLABFOLD_SANDBOX          rootfs directory (or set SB below)
#   COLABFOLD_HOST_LIB_PATH    extra library directories searched *after* the rootfs's
#                              own, default /usr/lib64:/usr/local/nvidia/lib64 — this is
#                              how the GPU driver's libcuda.so.1 is reached. A host
#                              library under a newer rootfs loader is the safe direction:
#                              the rootfs loader is newer than the driver's glibc.
#
# Kept bash-3-compatible on purpose (no negative array subscripts, no mapfile): this
# script itself runs under whatever the host provides, which may be old.

set -e

SB=${COLABFOLD_SANDBOX:-${SB:-/path/to/colabfold-toolchain.sandbox}}
LD=$SB/lib64/ld-linux-x86-64.so.2

if [ ! -x "$LD" ]; then
  echo "colabfold-exec: no loader at $LD" >&2
  echo "  set COLABFOLD_SANDBOX to the rootfs directory (see README.md)" >&2
  exit 127
fi

libpath=""
add_lib() {
  [ -d "$1" ] || return 0
  case ":$libpath:" in
    *":$1:"*) return 0 ;;
  esac
  libpath=${libpath:+$libpath:}$1
}

# The rootfs's own libraries first, in the order the binaries were linked against.
# targets/<arch>/lib is where current CUDA packages put everything, including the
# libcupti.so a --profile binary dlopens at run time; lib64 is the older name for it.
for d in \
    "$SB/usr/local/cuda/lib64" \
    "$SB/usr/local/cuda/targets/x86_64-linux/lib" \
    "$SB/usr/local/cuda/extras/CUPTI/lib64" \
    "$SB/usr/lib/x86_64-linux-gnu" \
    "$SB/lib/x86_64-linux-gnu" \
    "$SB/usr/lib" \
    "$SB/lib"; do
  add_lib "$d"
done

# ...then the host's driver directories, if the caller has not said otherwise.
host_dirs=${COLABFOLD_HOST_LIB_PATH-/usr/lib64:/usr/local/nvidia/lib64}
old_ifs=$IFS
IFS=:
for d in $host_dirs; do
  IFS=$old_ifs
  add_lib "$d"
  IFS=:
done
IFS=$old_ifs

export CUDA_HOME=$SB/usr/local/cuda
# Only stub directories: every name here resolves to a script that re-enters the rootfs
# loader, so the PATH order cannot put a rootfs binary in front of a host program.
export PATH="$SB/opt/cc-relay:$SB/usr/local/cuda/bin:$PATH"

if [ $# -eq 0 ]; then
  echo "usage: $0 <command> [args...]   (COLABFOLD_SANDBOX=$SB)" >&2
  exit 2
fi

if [ "$1" = info ]; then
  exec "$LD" --library-path "$libpath" "$SB/usr/bin/bash" -c '
    echo "rootfs:    '"$SB"'"
    echo "bash:      $(bash --version | head -1)"
    echo "nvcc:      $(nvcc --version | tail -1)"
    echo "gcc:       $(gcc --version | head -1)"
    echo "g++:       $(g++ --version | head -1)"
    echo "cuobjdump: $(cuobjdump --version | tail -1)"
  '
fi

# A path (relative or absolute) is started through the rootfs loader as it is: that is how
# a binary built *by* this toolchain has to be run.
case $1 in
  */*)
    cmd=$1
    shift
    exec "$LD" --library-path "$libpath" "$cmd" "$@"
    ;;
esac

# A tool the relay covers is called through its stub, which finds the rootfs and the
# loader on its own (and adds --sysroot for the compilers). Stubs are shell scripts, so
# they are started normally; anything else in the toolkit is a real binary and has to go
# through the rootfs loader like every other rootfs binary.
for d in "$SB/opt/cc-relay"; do
  if [ -x "$d/$1" ]; then
    cmd=$d/$1
    shift
    exec "$cmd" "$@"
  fi
done
for d in "$SB/usr/local/cuda/bin" "$SB/usr/local/cuda/nvvm/bin"; do
  if [ -x "$d/$1" ]; then
    cmd=$d/$1
    shift
    exec "$LD" --library-path "$libpath" "$cmd" "$@"
  fi
done

cmd=""
for d in "$SB/usr/bin" "$SB/bin"; do
  if [ -x "$d/$1" ]; then cmd=$d/$1; break; fi
done
if [ -z "$cmd" ]; then
  echo "colabfold-exec: $1 is not in the rootfs ($SB)" >&2
  exit 127
fi
shift
exec "$LD" --library-path "$libpath" "$cmd" "$@"
