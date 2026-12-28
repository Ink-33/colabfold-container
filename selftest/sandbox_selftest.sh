#!/bin/bash
# sandbox_selftest.sh — exercise the image the way it is used *without* a container
# runtime: copy the rootfs into a directory, then start every tool with the rootfs's own
# loader and check that children come back through the relay.
#
# Run inside the image (it needs root to copy /usr, and it copies ~7 GB):
#     docker run --rm <image> bash /opt/selftest/sandbox_selftest.sh
#
# It is the CI counterpart of the in-image self-checks: those run with / as the root, so
# the relay's root detection resolves to "/" and the "host loader" case cannot appear.
# Here the root is a directory, exactly as after unpacking the image archive, and a tool
# that fails to go back through the relay dies with a GLIBC version error.
#
# Pipelines that can close early are avoided on purpose: under `pipefail` a
# `cmd | head -1` reports the writer's SIGPIPE as a failure.

set -euo pipefail

SB=${SB:-/tmp/sandbox-selftest}
LD=$SB/lib64/ld-linux-x86-64.so.2
ROOTFS_LIBS=$SB/usr/lib/x86_64-linux-gnu:$SB/lib/x86_64-linux-gnu:$SB/usr/lib:$SB/lib

echo "=== disk before ==="
df -h / | tail -1

echo
echo "=== 1. unpack the rootfs into a directory (what a docker-archive becomes) ==="
rm -rf "$SB"
mkdir -p "$SB"
for d in usr bin sbin lib lib64 opt etc; do
  [ -e "/$d" ] || continue
  cp -a "/$d" "$SB/"
done
du -sh "$SB"
df -h / | tail -1

echo
echo "=== 2. the loader is where the relay expects it ==="
ls -l "$LD"

echo
echo "=== 3. versions, through the rootfs loader ==="
"$LD" --library-path "$ROOTFS_LIBS" "$SB/usr/bin/bash" --version > "$SB/v-bash.txt" 2>&1
head -1 "$SB/v-bash.txt"
grep -q 'version 5\.' "$SB/v-bash.txt"

# ...and through the relay's bash stub, which is what PATH resolves `bash` to under
# colabfold-exec.sh: anything that re-invokes the shell by name must get 5.1, not the host's.
"$SB/opt/cc-relay/bash" --version > "$SB/v-bash2.txt" 2>&1
head -1 "$SB/v-bash2.txt"
grep -q 'version 5\.' "$SB/v-bash2.txt"

"$SB/usr/local/cuda/bin/nvcc" --version > "$SB/v-nvcc.txt" 2>&1
tail -2 "$SB/v-nvcc.txt"
grep -q 'release 12\.8' "$SB/v-nvcc.txt"

# This rootfs exists to build ports whose only shipped architecture is sm_70. A toolkit that has
# dropped Volta compiles nothing here, so the deploy-time self-test asks the question directly
# rather than letting the first real build discover it.
"$SB/usr/local/cuda/bin/nvcc" --list-gpu-arch > "$SB/v-archs.txt" 2>&1
echo "gpu arches: $(tr '\n' ' ' < "$SB/v-archs.txt")"
grep -qx 'compute_70' "$SB/v-archs.txt"

"$SB/opt/cc-relay/gcc" --version > "$SB/v-gcc.txt" 2>&1
head -1 "$SB/v-gcc.txt"
"$SB/opt/cc-relay/g++" --version > "$SB/v-gxx.txt" 2>&1
head -1 "$SB/v-gxx.txt"

echo
echo "=== 4. compile a .so through the relay, then load it in a process started by the"
echo "       rootfs loader (compile = the driver found cc1/as/ld/crt; load = same libc) ==="
"$SB/opt/cc-relay/gcc" -O2 -fPIC -shared /opt/selftest/probe.c -o "$SB/tmp-libprobe.so"
"$SB/opt/cc-relay/gcc" -O2 /opt/selftest/dlopen_probe.c -o "$SB/tmp-dlopen-probe" -ldl
"$LD" --library-path "$ROOTFS_LIBS" "$SB/tmp-dlopen-probe" "$SB/tmp-libprobe.so" 42

echo
echo "=== 5. an actual CUDA build through the relay: nvcc runs cicc/ptxas/fatbinary from"
echo "       next to itself, which is why those names are stubs in the CUDA bin directory ==="
"$SB/usr/local/cuda/bin/nvcc" -O1 -std=c++17 -arch=sm_70 --threads 0 \
    -c /opt/selftest/kernel.cu -o "$SB/tmp-kernel.o"
"$SB/usr/local/cuda/bin/nvcc" -arch=sm_70 "$SB/tmp-kernel.o" -lcublas -lcublasLt -ldl \
    -o "$SB/tmp-kernel.bin"
"$SB/usr/local/cuda/bin/cuobjdump" -sass "$SB/tmp-kernel.bin" > "$SB/tmp-kernel.sass"
grep -m1 'probe_kernel' "$SB/tmp-kernel.sass"
echo "cuobjdump saw $(grep -c 'probe_kernel' "$SB/tmp-kernel.sass") mention(s) of probe_kernel"

echo
echo "=== 6. the GCC/toolkit *pairing* and the C library interfaces, in one unit:"
echo "       <immintrin.h> + std::to_chars(float) + copy_file_range, compiled and run ==="
"$SB/usr/local/cuda/bin/nvcc" -O2 -std=c++17 -arch=sm_70 /opt/selftest/compat.cu -o "$SB/tmp-compat.bin"
"$LD" --library-path "$ROOTFS_LIBS" "$SB/tmp-compat.bin"

echo
echo "=== 7. the same compile when nvcc is reached through PATH, as a build script does ==="
echo "       (PATH is exactly what colabfold-exec.sh exports: stub directories only) ==="
PATH="$SB/opt/cc-relay:$SB/usr/local/cuda/bin:/usr/bin:/bin" \
  nvcc -arch=sm_70 -c /opt/selftest/kernel.cu -o "$SB/tmp-kernel2.o"
ls -l "$SB/tmp-kernel2.o"
PATH="$SB/opt/cc-relay:$SB/usr/local/cuda/bin:/usr/bin:/bin" bash --version > "$SB/v-bash3.txt" 2>&1
head -1 "$SB/v-bash3.txt"
grep -q 'version 5\.' "$SB/v-bash3.txt"
echo "bash from PATH is the rootfs's, not the host's"

echo
echo "=== 8. cleanup (the image archive step needs the disk back) ==="
rm -rf "$SB"
df -h / | tail -1
echo "=== sandbox selftest PASSED ==="
