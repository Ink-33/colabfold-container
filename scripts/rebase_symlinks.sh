#!/bin/bash
# rebase_symlinks.sh — rewrite a rootfs's absolute symlinks as relative ones.
#
# Why this is required
# --------------------
# An OCI image is built to *be* the root filesystem, so it is full of absolute symlinks:
#
#   usr/lib64/ld-linux-x86-64.so.2 -> /lib/x86_64-linux-gnu/ld-linux-x86-64.so.2
#   usr/local/cuda                 -> /etc/alternatives/cuda
#   usr/local/cuda-12.4/bin/nvcc   -> /opt/cc-relay/shim
#
# Inside a container those are correct. In a rootfs used as a directory — which is what a
# site without unprivileged user namespaces is reduced to — they are not: `/lib/...` is
# the *host's* /lib, so every one of them either dangles or, worse, silently resolves to a
# host file of a different version. The failure surfaces as "no such file" for a binary
# that is plainly there, or as a glibc error inside the loader itself.
#
# Rewriting each absolute target as a relative one makes the tree self-contained without
# changing what it resolves to *as a root* (/lib64 -> usr/lib64 still finds the loader
# either way), so the same directory works both ways.
#
# Usage: rebase_symlinks.sh <rootfs>
# Idempotent: relative links are left alone, and it reports what it changed.

set -euo pipefail

ROOT=${1:-}
[ -n "$ROOT" ] || { echo "usage: $0 <rootfs>" >&2; exit 2; }
[ -d "$ROOT" ] || { echo "not a directory: $ROOT" >&2; exit 1; }
ROOT=$(cd "$ROOT" && pwd)

changed=0
total=0

# `find -type l` walks the real tree, so links reachable only through a symlinked
# directory (lib64/...) are not visited twice.
while IFS= read -r -d '' link; do
  target=$(readlink "$link")
  case $target in
    /*) ;;
    *) continue ;;
  esac

  dir=${link%/*}                 # absolute directory holding the link
  inner=${dir#"$ROOT"}           # its path inside the rootfs ("" for the root itself)
  depth=0
  if [ -n "$inner" ]; then
    # count components without arrays or external tools beyond parameter expansion
    rest=${inner#/}
    while [ -n "$rest" ]; do
      case $rest in
        */*) depth=$((depth + 1)); rest=${rest#*/} ;;
        *)   depth=$((depth + 1)); rest="" ;;
      esac
    done
  fi

  up=""
  i=0
  while [ $i -lt $depth ]; do up="../$up"; i=$((i + 1)); done
  new="$up${target#/}"

  total=$((total + 1))
  if [ "$new" != "$target" ]; then
    ln -sfn "$new" "$link"
    changed=$((changed + 1))
  fi
done < <(find "$ROOT" -type l -print0)

echo "rebase_symlinks: $total absolute symlink(s), $changed rewritten to relative"

# The two that matter most, verified by resolution rather than by reading the link.
for p in lib64/ld-linux-x86-64.so.2 usr/local/cuda/bin/nvcc; do
  if [ -x "$ROOT/$p" ]; then
    echo "  resolvable: $p -> $(readlink -f "$ROOT/$p")"
  else
    echo "  NOT resolvable: $p" >&2
  fi
done
