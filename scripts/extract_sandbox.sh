#!/bin/bash
# extract_sandbox.sh — turn a docker-archive image tarball into a plain rootfs directory,
# with no container runtime, no namespaces and no root.
#
# Why: a rootfs is only a directory tree, and colabfold-exec.sh needs nothing from the
# directory but its files and its dynamic loader. Where unprivileged user namespaces are
# disabled (user.max_user_namespaces=0) `apptainer exec` cannot start at all, but
# `apptainer build --fakeroot --sandbox` may still work — and if it does not, extracting
# the archive by hand always does.
#
# Usage:
#   extract_sandbox.sh <image.tar|image.tar.gz> <dest-dir>
#
# The destination must not exist, or be empty: mixing a new rootfs into an old one
# produces a tree that is neither.
#
# OCI layer semantics are honoured: each layer is applied in order, `.wh.<name>` deletes
# that name, `.wh..wh..opq` empties a directory before the layer's own entries land in it.

set -e
set -o pipefail

TAR=$1
DEST=$2

if [ -z "$TAR" ] || [ -z "$DEST" ]; then
  echo "usage: $0 <image.tar|image.tar.gz> <dest-dir>" >&2
  exit 2
fi
if [ ! -f "$TAR" ]; then
  echo "FATAL: $TAR not found" >&2
  exit 1
fi
if [ -d "$DEST" ] && [ -n "$(ls -A "$DEST" 2>/dev/null)" ]; then
  echo "FATAL: $DEST exists and is not empty" >&2
  exit 1
fi

WORK=$(mktemp -d "$(dirname "$DEST")/.extract.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

echo "=== 1. unpack the archive and read its manifest ==="
date
case $TAR in
  *.gz|*.tgz) gzip -dc "$TAR" | tar -xf - -C "$WORK" ;;
  *)          tar -xf "$TAR" -C "$WORK" ;;
esac

# docker-archive's manifest.json is compact JSON written by `docker save`:
#   [{"Config":"<sha>.json","RepoTags":[...],"Layers":["<sha>/layer.tar", ...]}]
LAYERS=$WORK/layers.txt
grep -o '"Layers":\[[^]]*\]' "$WORK/manifest.json" \
  | sed 's/^"Layers":\[//; s/\]$//' \
  | tr ',' '\n' \
  | tr -d '"' > "$LAYERS"
if [ ! -s "$LAYERS" ]; then
  echo "FATAL: no layers found in $WORK/manifest.json (is this a docker-archive?)" >&2
  exit 1
fi
echo "layers:"; cat "$LAYERS"

echo
echo "=== 2. apply the layers in order, with whiteout handling ==="
date
mkdir -p "$DEST"

# A layer is not always a plain tar. `docker save` from a classic image store writes
# <id>/layer.tar; the same command on a containerd-backed store writes OCI blobs
# (blobs/sha256/<digest>) that are already gzip- or zstd-compressed. Sniff the magic
# rather than trusting either layout.
unpack() {
  local file=$1 dest=$2 magic
  magic=$(head -c 4 "$file" | od -An -tx1 | tr -d ' \n')
  case $magic in
    1f8b*)
      gzip -dc "$file" | tar -xf - -C "$dest" --no-same-owner --delay-directory-restore ;;
    28b52ffd)
      if ! command -v zstd >/dev/null 2>&1; then
        echo "FATAL: $file is zstd-compressed and zstd is not installed" >&2
        return 1
      fi
      zstd -dc "$file" | tar -xf - -C "$dest" --no-same-owner --delay-directory-restore ;;
    *)
      tar -xf "$file" -C "$dest" --no-same-owner --delay-directory-restore ;;
  esac
}

while IFS= read -r layer; do
  echo "  layer: $layer"
  # --no-same-owner: the archive's numeric owners mean nothing here and need root.
  # --delay-directory-restore: a directory's own mode is applied after its contents, so
  #   a read-only directory in the archive does not block the entries written into it.
  unpack "$WORK/$layer" "$DEST"
  # ...and across layers: an image may ship 0555 directories, and the next layer still
  # has to be written into them. Owner-write is restored, nothing else is touched.
  find "$DEST" -type d ! -perm -u+w -exec chmod u+w {} + 2>/dev/null || true
  while IFS= read -r -d '' wh; do
    d=${wh%/*}
    b=${wh##*/}
    if [ "$b" = ".wh..wh..opq" ]; then
      find "$d" -mindepth 1 -maxdepth 1 ! -name '.wh.*' -exec rm -rf {} +
    else
      rm -rf "$d/${b#.wh.}"
    fi
    rm -f "$wh"
  done < <(find "$DEST" -name '.wh.*' -print0)
done < "$LAYERS"

echo
echo "=== 3. rebase absolute symlinks so the tree works without a chroot ==="
date
here=$(cd "$(dirname "$0")" && pwd)
if [ -x "$here/rebase_symlinks.sh" ]; then
  bash "$here/rebase_symlinks.sh" "$DEST"
else
  echo "FATAL: rebase_symlinks.sh not found next to this script ($here)" >&2
  exit 1
fi

echo
echo "=== 4. self-check: the files the launcher and the relay need ==="
date
missing=0
for f in lib64/ld-linux-x86-64.so.2 \
         usr/bin/bash \
         usr/bin/gcc-12 \
         usr/include/zlib.h \
         opt/cc-relay/shim \
         usr/local/cuda/bin/nvcc \
         usr/local/cuda/bin/nvcc.real \
         usr/local/cuda/bin/ptxas.real \
         usr/local/cuda/nvvm/bin/cicc.real \
         usr/local/cuda/lib64/libcublas.so.12 \
         usr/local/cuda/extras/CUPTI/include/cupti.h; do
  if [ -e "$DEST/$f" ]; then
    echo "  present: $f"
  else
    echo "  MISSING: $f"
    missing=1
  fi
done
chmod +x "$DEST/opt/cc-relay/shim" 2>/dev/null || true

echo
du -sh "$DEST"
if [ $missing -ne 0 ]; then
  echo "FATAL: the rootfs is incomplete — do not use it" >&2
  exit 1
fi
echo "=== extract done ==="
date
