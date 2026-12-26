#!/bin/bash
# fetch_image.sh — resolve an artifact's signed download URL and fetch it with aria2c.
#
# Why this shape
# --------------
# GitHub's artifact download endpoint needs a token and hands out a short-lived signed URL
# in a redirect. The signed URL itself is *not* authenticated, which is what makes a
# multi-connection, resumable fetch possible:
#
#   token → GET archive_download_url (302) → Location: <blob URL with sig=...>
#         → aria2c -x16 -s16 -c <that URL>
#
# So the token is used once, for one header-only request; it is never written to a file, a
# log, or this script. The signed URL is printed redacted (host and whether it carries a
# signature), because pasting it somewhere it can be harvested defeats the point of it
# expiring.
#
# The archive is a zip: it contains colabfold-toolchain.tar.gz and its .sha256. Both are
# checked here, against the checksum this run published. A mismatch stops the script
# before anything is unpacked or copied.
#
# Usage
#   scripts/fetch_image.sh --out-dir DIR [--repo OWNER/REPO] [--artifact NAME]
#                          [--run-id ID] [--keep-zip]
#
#   --repo       default: the repository this checkout came from (gh resolves it)
#   --artifact   default: colabfold-toolchain
#   --run-id     default: the newest run that has that artifact
#   --sha256     expected sha256 of colabfold-toolchain.tar.gz; default: read from the
#                artifact itself, and print it so it can be recorded as the baseline
#
# Requires: gh (authenticated), aria2c, unzip, sha256sum.

set -euo pipefail

REPO=""
ARTIFACT=colabfold-toolchain
OUT_DIR=""
RUN_ID=""
EXPECT_SHA=""
KEEP_ZIP=0

while [ $# -gt 0 ]; do
  case $1 in
    --repo)     REPO=$2; shift 2 ;;
    --artifact) ARTIFACT=$2; shift 2 ;;
    --out-dir)  OUT_DIR=$2; shift 2 ;;
    --run-id)   RUN_ID=$2; shift 2 ;;
    --sha256)   EXPECT_SHA=$2; shift 2 ;;
    --keep-zip) KEEP_ZIP=1; shift ;;
    -h|--help)  sed -n '2,32p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -n "$OUT_DIR" ] || { echo "--out-dir is required" >&2; exit 2; }
mkdir -p "$OUT_DIR"

command -v aria2c >/dev/null || { echo "aria2c is required" >&2; exit 127; }
command -v unzip  >/dev/null || { echo "unzip is required" >&2; exit 127; }
TOKEN=$(gh auth token) || { echo "gh is not authenticated (gh auth login)" >&2; exit 1; }

if [ -z "$REPO" ]; then
  REPO=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
fi
echo "repo:     $REPO"
echo "artifact: $ARTIFACT"

# --- 1. find the artifact (id, size, expiry) -------------------------------------------
# `gh api --jq` uses the jq that ships inside gh, so no jq binary is needed on the host.
if [ -z "$RUN_ID" ]; then
  RUN_ID=$(gh api "repos/$REPO/actions/artifacts?per_page=100" \
    --jq ".artifacts[] | select(.name==\"$ARTIFACT\") | .workflow_run.id" | head -1)
  [ -n "$RUN_ID" ] || { echo "no artifact named $ARTIFACT found" >&2; exit 1; }
fi
ID=$(gh api "repos/$REPO/actions/runs/$RUN_ID/artifacts" \
  --jq ".artifacts[] | select(.name==\"$ARTIFACT\") | .id" | head -1)
[ -n "$ID" ] || { echo "artifact $ARTIFACT not found in run $RUN_ID" >&2; exit 1; }
SIZE=$(gh api "repos/$REPO/actions/runs/$RUN_ID/artifacts" \
  --jq ".artifacts[] | select(.name==\"$ARTIFACT\") | .size_in_bytes" | head -1)
EXPIRES=$(gh api "repos/$REPO/actions/runs/$RUN_ID/artifacts" \
  --jq ".artifacts[] | select(.name==\"$ARTIFACT\") | .expires_at" | head -1)
WORKFLOW_SHA=$(gh api "repos/$REPO/actions/runs/$RUN_ID" --jq .head_sha)

echo "run:      $RUN_ID"
echo "commit:   $WORKFLOW_SHA"
echo "id:       $ID"
echo "bytes:    $SIZE"
echo "expires:  $EXPIRES"

# --- 2. one authenticated header-only request, to read the redirect --------------------
ARCHIVE_URL="repos/$REPO/actions/artifacts/$ID/zip"
LOCATION=$(curl -sS -o /dev/null -D - \
  -H "Authorization: Bearer $TOKEN" \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/$ARCHIVE_URL" \
  | tr -d '\r' | awk 'tolower($1)=="location:"{print $2}')
[ -n "$LOCATION" ] || { echo "no Location header from the artifact endpoint" >&2; exit 1; }

# Redacted on purpose: host + whether it is signed. The full URL is a bearer credential
# for ~1 minute and goes straight to aria2c, never to a terminal or a file.
HOST=$(printf '%s' "$LOCATION" | sed -E 's#^[a-z]+://([^/]+)/.*#\1#')
case "$LOCATION" in
  *sig=*) SIGNED="yes" ;;
  *)      SIGNED="no"  ;;
esac
echo "resolved: host=$HOST signed_request=$SIGNED"

# --- 3. fetch with aria2c (multi-connection, resumable) --------------------------------
ZIP=$OUT_DIR/artifact.zip
echo
echo "downloading with aria2c -x16 -s16 -c ..."
aria2c -x16 -s16 -c --auto-file-renaming=false --allow-overwrite=true \
  -d "$OUT_DIR" -o artifact.zip "$LOCATION"

# --- 4. unpack and verify --------------------------------------------------------------
echo
echo "unpacking ..."
unzip -o -q "$ZIP" -d "$OUT_DIR"
ls -lh "$OUT_DIR"

ARCHIVE=$OUT_DIR/colabfold-toolchain.tar.gz
[ -f "$ARCHIVE" ] || { echo "the artifact does not contain colabfold-toolchain.tar.gz" >&2; exit 1; }

ACTUAL=$(sha256sum "$ARCHIVE" | cut -d' ' -f1)
echo
echo "sha256 (computed): $ACTUAL"
if [ -z "$EXPECT_SHA" ] && [ -f "$ARCHIVE.sha256" ]; then
  EXPECT_SHA=$(cut -d' ' -f1 "$ARCHIVE.sha256")
  echo "sha256 (in the artifact): $EXPECT_SHA"
fi
if [ -n "$EXPECT_SHA" ]; then
  if [ "$ACTUAL" != "$EXPECT_SHA" ]; then
    echo "FATAL: sha256 mismatch - do not use this download" >&2
    exit 1
  fi
  echo "sha256 OK (matches)"
fi

# --- 5. the small metadata file to keep ------------------------------------------------
{
  echo "repo=$REPO"
  echo "run_id=$RUN_ID"
  echo "commit=$WORKFLOW_SHA"
  echo "artifact_name=$ARTIFACT"
  echo "artifact_id=$ID"
  echo "artifact_bytes=$SIZE"
  echo "artifact_expires_at=$EXPIRES"
  echo "archive_sha256=$ACTUAL"
  echo "fetched_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$OUT_DIR/image-meta.txt"
cat "$OUT_DIR/image-meta.txt"

[ "$KEEP_ZIP" = 1 ] || rm -f "$ZIP"
echo
echo "done: $ARCHIVE"
