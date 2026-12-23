#!/usr/bin/env bash
# vcpkg binary archives for the client build jobs, in two layers:
#
#   .cache/vcpkg        what qtclient CI publishes on GHCR. Read only here, and never
#                       saved to the Actions cache (1-2.5 GB per platform of a 10 GB quota).
#   .cache/vcpkg-local  archives GHCR did not have, built by this repo's jobs. Normally
#                       empty; the self-hosted Mac needs it, because its compiler differs
#                       from the hosted runner's and no GHCR archive matches.
#
#   vcpkg-cache.sh pull <image> <triplet> <vcpkg.json>
#     Fetch the GHCR layer. Outputs `prefix`, the Actions cache key prefix of the local layer.
#   vcpkg-cache.sh layer
#     Point vcpkg at both layers. Run after ci-setup.sh, which sets VCPKG_BINARY_SOURCES.
#   vcpkg-cache.sh changed
#     Outputs `changed`: whether this job added archives to the local layer.
set -euo pipefail

CMD="${1:?pull|layer|changed}"
ROOT="${GITHUB_WORKSPACE:?}/.cache"
SHARED="$ROOT/vcpkg"
LOCAL="$ROOT/vcpkg-local"
COUNT_FILE="${RUNNER_TEMP:?}/vcpkg-local.count"

count_local() { find "$LOCAL" -type f -name '*.zip' 2>/dev/null | wc -l | tr -d ' '; }

case "$CMD" in
  pull)
    image="${2:?ghcr image}" triplet="${3:?triplet}" manifest="${4:?vcpkg.json}"
    # shellcheck source=../.github/actions/cache-common.sh
    source "$(dirname "$0")/../.github/actions/cache-common.sh"
    baseline="$(cache_baseline12 "" "$manifest")"
    mkdir -p "$SHARED"
    # Public package: a token of another org gets 403 where anonymous works.
    oras logout ghcr.io 2>/dev/null || true
    cache_oras_pull_vcpkg "$image" "$triplet-$baseline" "$SHARED"
    echo "prefix=vcpkg-local-$triplet-$baseline-" >> "$GITHUB_OUTPUT"
    ;;
  layer)
    mkdir -p "$SHARED" "$LOCAL"
    count_local > "$COUNT_FILE"
    echo "VCPKG_BINARY_SOURCES=clear;files,$SHARED,read;files,$LOCAL,readwrite" >> "$GITHUB_ENV"
    echo "[vcpkg-cache] local layer: $(cat "$COUNT_FILE") archives"
    ;;
  changed)
    # No count file: the job failed before `layer`, so nothing was built.
    before="$(cat "$COUNT_FILE" 2>/dev/null || count_local)"
    after="$(count_local)"
    changed=false
    [[ "$after" -gt "$before" ]] && changed=true
    echo "[vcpkg-cache] local layer: $before → $after archives"
    echo "changed=$changed" >> "$GITHUB_OUTPUT"
    ;;
  *)
    echo "usage: $0 pull|layer|changed" >&2
    exit 2
    ;;
esac
