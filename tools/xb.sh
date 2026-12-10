#!/bin/bash
# xb <verb> [args...]  — post a command to camhoc/xtool-box-remote#1 and wait for the app's reply.
# xb run 'ls -la'   xb input text   xb stop   xb status   xb screen   xb log linux 200   xb start
# Env: XB_WAIT (seconds, default 120)
set -euo pipefail
R=camhoc/xtool-box-remote; I=1; WAIT=${XB_WAIT:-120}
verb=$1; shift || true
if [ "$verb" = run ]; then body=$(printf 'xtool-box run\n```\n%s\n```' "$*"); else body="xtool-box $verb${*:+ $*}"; fi
id=$(gh api repos/$R/issues/$I/comments -f body="$body" --jq .id)
echo "posted $id"
end=$((SECONDS+WAIT))
while [ $SECONDS -lt $end ]; do
  sleep 5
  out=$(gh api "repos/$R/issues/$I/comments?per_page=100&since=$(date -u -d '-30 min' +%FT%TZ)" \
     --jq ".[] | select(.id > $id) | select(.body|startswith(\"xtool-box result\") or startswith(\"xtool-box output\")) | \"--- \" + (.id|tostring) + \"\n\" + .body")
  if [ -n "$out" ]; then echo "$out"; echo "$out" | grep -q '^xtool-box result' && exit 0; id=$(gh api "repos/$R/issues/$I/comments?per_page=100&since=$(date -u -d '-30 min' +%FT%TZ)" --jq 'map(.id)|max'); fi
done
echo "(no result yet after ${WAIT}s)"; exit 2
