#!/usr/bin/env bash
# Delete the Actions cache entries that <keep-key> replaces: same prefix, created
# before it. Entries are immutable, so every build saves a new one; without this a few
# builds fill the 10 GB quota and GitHub evicts entries still in use.
#
# Usage: prune-actions-cache.sh <key-prefix> <keep-key>
# Env: GH_TOKEN (actions: write), GITHUB_REPOSITORY, GITHUB_REF
set -euo pipefail

PREFIX="${1:?key prefix}"
KEEP="${2:?key to keep}"

command -v gh >/dev/null 2>&1 || { echo "[prune-cache] gh missing — skip"; exit 0; }

ids="$(gh api --method GET --paginate "repos/$GITHUB_REPOSITORY/actions/caches" \
  -f key="$PREFIX" -f ref="$GITHUB_REF" -f per_page=100 \
  --jq '.actions_caches[] | [.id, .created_at, .key] | @tsv' \
  | KEEP="$KEEP" python3 -c '
import os, sys
rows = [l.rstrip("\r\n").split("\t") for l in sys.stdin if l.strip()]
keep = [created for _, created, key in rows if key == os.environ["KEEP"]]
# The save failed or is not listed yet: the older entries are all there is.
if keep:
    print("\n".join(i for i, created, _ in rows if created < keep[0]))
')"
for id in $ids; do
  id="${id%$'\r'}"
  gh api --method DELETE "repos/$GITHUB_REPOSITORY/actions/caches/$id" >/dev/null \
    && echo "[prune-cache] deleted $id" || echo "[prune-cache] could not delete $id"
done
