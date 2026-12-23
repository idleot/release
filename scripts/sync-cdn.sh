#!/usr/bin/env bash
# Rsync an assembled CDN delta onto the Coolify host volume.
#   sync-cdn.sh blobs <site-dir>    # upload immutable trees, stage launcher/ (safe before gate)
#   sync-cdn.sh flip <site-dir>     # swap latest/ + releases/ + launcher/ (after gate), GC host store
#   sync-cdn.sh push <site-dir>     # blobs + flip
#   sync-cdn.sh verify              # host tree + docker volume mount healthy
#   sync-cdn.sh rollback            # restore previous latest/ + launcher/ on host
#
# Env (required):
#   CDN_SSH_HOST   e.g. idleot.com
#   CDN_SSH_USER   default root
# Optional:
#   CDN_SSH_KEY      private key PEM (CI secret). When unset, uses the local
#                    ssh agent / default identity (BatchMode).
#   CDN_REMOTE_ROOT  default /data/idleot-cdn
#
# Host volume is source of truth. content/packs/client/<rev>/launcher/<ver>
# are content-addressed or versioned — --ignore-existing so re-extracts with
# fresh mtimes do not re-upload multi-GB trees. latest/ and releases/ flip
# live traffic and use --delete.
set -euo pipefail

: "${CDN_SSH_HOST:?}"
CDN_SSH_USER="${CDN_SSH_USER:-root}"
CDN_REMOTE_ROOT="${CDN_REMOTE_ROOT:-/data/idleot-cdn}"
KEY_FILE="${RUNNER_TEMP:-/tmp}/cdn_ssh_key"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cmd="${1:-}"
shift || true

# Keepalive + a few connection attempts: flip opens many short rsync sessions
# and the host has reset mid-kex under load (v1.0.220 Deploy CDN).
SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o BatchMode=yes
  -o ServerAliveInterval=15 -o ServerAliveCountMax=4
  -o ConnectionAttempts=3)

setup_ssh() {
  if [[ -n "${CDN_SSH_KEY:-}" ]]; then
    umask 077
    printf '%s\n' "$CDN_SSH_KEY" > "$KEY_FILE"
    if ! grep -q 'BEGIN .*PRIVATE KEY' "$KEY_FILE"; then
      echo "::error::CDN_SSH_KEY does not look like a PEM private key"
      exit 1
    fi
    SSH=(ssh -i "$KEY_FILE" -o IdentitiesOnly=yes "${SSH_OPTS[@]}"
      "${CDN_SSH_USER}@${CDN_SSH_HOST}")
    RSYNC_SSH="ssh -i $KEY_FILE -o IdentitiesOnly=yes ${SSH_OPTS[*]}"
  else
    echo "[sync-cdn] CDN_SSH_KEY unset — using default ssh identity for ${CDN_SSH_USER}@${CDN_SSH_HOST}"
    SSH=(ssh "${SSH_OPTS[@]}" "${CDN_SSH_USER}@${CDN_SSH_HOST}")
    RSYNC_SSH="ssh ${SSH_OPTS[*]}"
  fi
}

# Retry bare ssh and rsync on unexplained SSH drops (exit 255 / kex reset).
# Blobs starts with remote mkdir — without this the first mid-kex reset aborts
# the whole assemble job before any rsync_retry runs.
ssh_retry() {
  local attempt=1 max=5 rc
  while true; do
    # Not `if cmd; then …; fi; rc=$?`: that is the status of the `if`, always 0.
    rc=0
    "${SSH[@]}" "$@" || rc=$?
    [[ $rc -eq 0 ]] && return 0
    if [[ $rc -ne 255 ]] || [[ $attempt -ge $max ]]; then
      return "$rc"
    fi
    echo "[sync-cdn] ssh drop (rc=$rc) — retry ${attempt}/${max} in $((attempt * 3))s"
    sleep $((attempt * 3))
    attempt=$((attempt + 1))
  done
}

remote() { ssh_retry "$@"; }

rsync_retry() {
  local attempt=1 max=5 rc
  while true; do
    rc=0
    rsync "$@" || rc=$?
    [[ $rc -eq 0 ]] && return 0
    # 255 = ssh protocol / connection failure; other codes are content errors.
    if [[ $rc -ne 255 ]] || [[ $attempt -ge $max ]]; then
      return "$rc"
    fi
    echo "[sync-cdn] rsync ssh drop (rc=$rc) — retry ${attempt}/${max} in $((attempt * 3))s"
    sleep $((attempt * 3))
    attempt=$((attempt + 1))
  done
}

# Coolify names dockerimage apps as <uuid>-<timestamp>, not idleot-cdn.
# Prefer image ghcr.io/idleot/cdn; fall back to name / mount path.
cdn_container_id_cmd() {
  cat <<'EOS'
cid="$(docker ps --format '{{.ID}}\t{{.Names}}\t{{.Image}}' | awk -F'\t' '
  $3 ~ /(^|\/)cdn(:|$)/ || $3 ~ /idleot\/cdn/ { print $1; exit }
  $2 ~ /(^|-)idleot-cdn($|-)/ { print $1; exit }
')"
if [[ -z "$cid" ]]; then
  cid="$(docker ps -q | while read -r id; do
    docker inspect "$id" --format '{{.Id}} {{range .Mounts}}{{println .Source .Destination}}{{end}}' \
      | awk '$2 ~ /idleot-cdn/ && $3 == "/usr/share/nginx/html" { print substr($1,1,12); exit }'
  done)"
fi
EOS
}

reload_nginx() {
  remote bash -s <<EOF
set -euo pipefail
$(cdn_container_id_cmd)
if [[ -n "\${cid:-}" ]]; then
  docker exec "\$cid" nginx -s reload 2>/dev/null || true
fi
EOF
}

# Fail fast when Coolify started the thin image without the host volume mount
# (serves stock nginx welcome + baked /healthz, 404 on /latest/*).
# require_release=1 also demands latest/release.json on host and in the container.
verify_cdn() {
  local require_release="${1:-1}"
  remote bash -s <<EOF
set -euo pipefail
HTML='${CDN_REMOTE_ROOT}/html'
REQUIRE_RELEASE='${require_release}'
$(cdn_container_id_cmd)
if [[ -z "\${cid:-}" ]]; then
  echo "::error::no running idleot/cdn container (Coolify uuid name or ghcr.io/idleot/cdn)"
  docker ps --format '{{.Names}} {{.Image}}' || true
  exit 1
fi
mount_ok="\$(docker inspect "\$cid" --format '{{range .Mounts}}{{println .Source .Destination}}{{end}}' \
  | awk '\$2 == "/usr/share/nginx/html" && \$1 ~ /idleot-cdn/ {print "yes"; exit}')"
if [[ "\$mount_ok" != "yes" ]]; then
  echo "::error::cdn container is not mounting ${CDN_REMOTE_ROOT}/html at /usr/share/nginx/html"
  echo "::error::Coolify custom_docker_run_options must include: -v ${CDN_REMOTE_ROOT}/html:/usr/share/nginx/html:ro"
  echo "::error::Redeploy often drops the mount — restart the app after setting run options."
  docker inspect "\$cid" --format '{{range .Mounts}}{{println .Source "->" .Destination}}{{end}}' || true
  exit 1
fi
if [[ "\$REQUIRE_RELEASE" == "1" ]]; then
  if [[ ! -f "\$HTML/latest/release.json" ]]; then
    echo "::error::host missing \$HTML/latest/release.json — flip/blobs did not land"
    ls -la "\$HTML" 2>/dev/null || true
    exit 1
  fi
  if ! docker exec "\$cid" test -f /usr/share/nginx/html/latest/release.json; then
    echo "::error::volume mounted but container cannot see latest/release.json"
    exit 1
  fi
fi
echo "[sync-cdn] verify ok (mount\${REQUIRE_RELEASE:+ + release.json}) cid=\$cid"
EOF
}

# macOS ships an older rsync without --info=stats2; --stats works everywhere.
RSYNC_STATS=(--stats)

# Immutable trees: skip files already on the host (digest/version paths).
push_immutable() {
  local name="$1"
  [[ -d "${site}/${name}" ]] || return 0
  remote "mkdir -p '${CDN_REMOTE_ROOT}/html/${name}'"
  rsync_retry -a --ignore-existing "${RSYNC_STATS[@]}" -e "$RSYNC_SSH" \
    "${site}/${name}/" "${CDN_SSH_USER}@${CDN_SSH_HOST}:${CDN_REMOTE_ROOT}/html/${name}/"
}

# Mutable trees: update in place (no --delete of extras).
push_mutable() {
  local name="$1"
  [[ -d "${site}/${name}" ]] || return 0
  remote "mkdir -p '${CDN_REMOTE_ROOT}/html/${name}'"
  rsync_retry -a "${RSYNC_STATS[@]}" -e "$RSYNC_SSH" \
    "${site}/${name}/" "${CDN_SSH_USER}@${CDN_SSH_HOST}:${CDN_REMOTE_ROOT}/html/${name}/"
}

# Replace one directory wholesale (delete stale files inside it only).
replace_tree() {
  local name="$1"
  [[ -d "${site}/${name}" ]] || return 0
  remote "mkdir -p '${CDN_REMOTE_ROOT}/html/${name}'"
  rsync_retry -a --delete "${RSYNC_STATS[@]}" -e "$RSYNC_SSH" \
    "${site}/${name}/" "${CDN_SSH_USER}@${CDN_SSH_HOST}:${CDN_REMOTE_ROOT}/html/${name}/"
}

push_blobs() {
  for d in content packs client; do
    push_immutable "$d"
  done
  if [[ -d "${site}/launcher" ]]; then
    push_launcher
  fi
  # extras/ = loose Magical Archive JSON for /play (spells.json + spells-previews.json).
  for d in installers assets images extras; do
    push_mutable "$d"
  done
}

launcher_host() {
  remote "python3 - $1 '${CDN_REMOTE_ROOT}' ${2:-}" <"${SCRIPT_DIR}/cdn-launcher-host.py"
}

# launcher/<ver>/ is versioned and goes straight in. The files that keep their name
# (*-current, tibiametadata.json, /download archives) are what installed launchers
# update from: they wait in next-launcher/ for the flip.
push_launcher() {
  local child name id
  local -a packages=() others=() versioned=()
  for child in "${site}/launcher"/*; do
    [[ -e "$child" ]] || continue
    name="$(basename "$child")"
    if [[ -d "$child" && "$name" == *-current ]]; then
      # Never replace a live tip with an empty stub: a tip has one of these files.
      if [[ "$name" == assets-current || -f "${child}/package.json" ]]; then
        packages+=("$child")
      elif [[ -f "${child}/minimap.json" || -f "${child}/mods.json" ]] \
        || compgen -G "${child}/*.wasm" >/dev/null \
        || compgen -G "${child}/tibia.js" >/dev/null \
        || compgen -G "${child}/launcher.js" >/dev/null; then
        others+=("$child")
      else
        echo "[sync-cdn] skip empty tip launcher/${name} (no package.json/wasm/js/minimap) — leave host alone"
      fi
      continue
    fi
    case "$name" in
      tibiametadata.json|hints.json|*.json.version|IdleOT-*.dmg|IdleOT-*.zip|IdleOT-*.run|IdleOT-*.exe)
        others+=("$child") ;;
      *) versioned+=("$child") ;;
    esac
  done
  local -a rsync_opts=(-a "${RSYNC_STATS[@]}" -e "$RSYNC_SSH")
  local dest="${CDN_SSH_USER}@${CDN_SSH_HOST}:${CDN_REMOTE_ROOT}"
  remote "mkdir -p '${CDN_REMOTE_ROOT}/html/launcher'"
  if [[ ${#versioned[@]} -gt 0 ]]; then
    rsync_retry --ignore-existing "${rsync_opts[@]}" "${versioned[@]}" "${dest}/html/launcher/"
  fi
  [[ $((${#packages[@]} + ${#others[@]})) -gt 0 ]] || return 0

  remote "rm -rf '${CDN_REMOTE_ROOT}/next-launcher' && mkdir -p '${CDN_REMOTE_ROOT}/next-launcher'"
  # Every payload of these packages was just pushed to content/: the host links it.
  if [[ ${#packages[@]} -gt 0 ]]; then
    rsync_retry --exclude='*.lzma' "${rsync_opts[@]}" "${packages[@]}" "${dest}/next-launcher/"
  fi
  if [[ ${#others[@]} -gt 0 ]]; then
    rsync_retry "${rsync_opts[@]}" "${others[@]}" "${dest}/next-launcher/"
  fi
  # Reuse marker: the bundle has only the lists of assets-current, the files stay.
  if [[ -f "${site}/.idleot/reuse-assets" && -d "${site}/launcher/assets-current" ]]; then
    remote "touch '${CDN_REMOTE_ROOT}/next-launcher/assets-current/.lists-only'"
  fi
  # The flip job has latest/ only, so the id of this launcher tree travels there.
  id="$(cd "${site}/launcher" && find . -type f ! -name '*.lzma' -exec shasum -a 256 {} + | LC_ALL=C sort -k2 | shasum -a 256 | cut -c1-16)"
  mkdir -p "${site}/latest"
  (umask 022; rm -f "${site}/latest/launcher-id"; printf '%s\n' "$id" >"${site}/latest/launcher-id")
  launcher_host stage "$id"
}

flip_launcher() {
  [[ -f "${site}/latest/launcher-id" ]] || return 0
  local id
  id="$(cat "${site}/latest/launcher-id")"
  launcher_host flip "$id"
  [[ "$(remote "cat '${CDN_REMOTE_ROOT}/launcher-id'")" == "$id" ]] \
    || { echo "::error::launcher files did not flip to $id"; return 1; }
}

# Drop host client/<rev> and launcher/<ver> not listed in this assemble's history.
prune_host_history() {
  local sources="${site}/latest/sources.json"
  [[ -f "$sources" ]] || return 0
  local wasm_keep launcher_keep
  wasm_keep="$(python3 -c "import json; h=json.load(open(r'''$sources''')).get('history') or {}; print(' '.join(h.get('wasm') or []))")"
  launcher_keep="$(python3 -c "import json; h=json.load(open(r'''$sources''')).get('history') or {}; print(' '.join(h.get('launcher') or []))")"
  remote bash -s <<EOF
set -euo pipefail
HTML='${CDN_REMOTE_ROOT}/html'
prune_one() {
  local sub="\$1"; shift
  local -a keep=("\$@")
  [[ -d "\$HTML/\$sub" ]] || return 0
  local d name k found
  for d in "\$HTML/\$sub"/*; do
    [[ -d "\$d" ]] || continue
    name="\${d##*/}"
    # CIP live tips (launcher-web-current, tibiaclient-*-current, assets-current)
    # are not version history — never prune them.
    [[ "\$name" == *-current ]] && continue
    found=0
    for k in "\${keep[@]+"\${keep[@]}"}"; do
      [[ "\$name" == "\$k" ]] && { found=1; break; }
    done
    if [[ \$found -eq 0 ]]; then
      echo "[sync-cdn] pruning \$sub/\$name"
      rm -rf "\$d"
    fi
  done
}
prune_one client ${wasm_keep}
prune_one launcher ${launcher_keep}
EOF
}

# Drop host content/ blobs and packs/ zips no kept list references (assemble
# prunes only its workspace; the host store is append-only otherwise). Runs
# after the flip, so the new lists and the rollback snapshot are both on disk.
# CDN_GC=0 skips; a refusal (broken flip) warns and keeps everything.
gc_host_store() {
  [[ "${CDN_GC:-1}" == "0" ]] && { echo "[sync-cdn] CDN_GC=0 — host store GC skipped"; return 0; }
  remote "python3 - '${CDN_REMOTE_ROOT}' ${CDN_GC_GRACE_HOURS:-48}" <"${SCRIPT_DIR}/gc-cdn-host.py" \
    || echo "::warning::host store GC refused — nothing deleted"
}

flip_manifests() {
  [[ -f "$site/latest/release.json" ]] || { echo "::error::missing $site/latest/release.json"; exit 1; }

  # last-flip = the workflow run that owns previous-latest/ and previous-launcher/. Its own re-run keeps the
  # snapshot, and rollback leaves the host alone when its run never got here.
  remote bash -s <<EOF
set -euo pipefail
ROOT='${CDN_REMOTE_ROOT}'
RUN='${GITHUB_RUN_ID:-}'
mkdir -p "\$ROOT/html" "\$ROOT/previous-latest"
if [[ -n "\$RUN" && "\$(cat "\$ROOT/last-flip" 2>/dev/null)" == "\$RUN" ]]; then
  echo "[sync-cdn] run \$RUN flipped before — keep its snapshot"
elif [[ -d "\$ROOT/html/latest" ]]; then
  rm -rf "\$ROOT/previous-latest"
  mkdir -p "\$ROOT/previous-latest"
  cp -a "\$ROOT/html/latest/." "\$ROOT/previous-latest/"
  rm -rf "\$ROOT/previous-launcher"
fi
echo "\$RUN" > "\$ROOT/last-flip"
EOF

  replace_tree latest
  # If assemble omitted things-* (manifests-only previous), pull host copies
  # into the site tree so --delete does not wipe /play sprite lists. Same for
  # the lists the outgoing release names (previous-latest/release.json): the
  # rollback snapshot must keep resolving after the flip.
  if [[ -d "${site}/releases" ]]; then
    {
      remote "ls -d ${CDN_REMOTE_ROOT}/html/releases/things-* 2>/dev/null || true"
      remote "python3 - --outgoing-lists '${CDN_REMOTE_ROOT}'" <"${SCRIPT_DIR}/gc-cdn-host.py"
    } | while read -r d; do
      [[ -n "$d" ]] || continue
      name="$(basename "$d")"
      if [[ ! -d "${site}/releases/${name}" ]]; then
        echo "[sync-cdn] merge host releases/${name} into site before flip"
        mkdir -p "${site}/releases/${name}"
        rsync_retry -a -e "$RSYNC_SSH" \
          "${CDN_SSH_USER}@${CDN_SSH_HOST}:${d}/" "${site}/releases/${name}/"
      fi
    done
  fi
  replace_tree releases
  # Last: installed launchers update from these, so all the rest is up by then.
  flip_launcher

  for f in healthz hints.json; do
    if [[ -f "${site}/${f}" ]]; then
      rsync_retry -a -e "$RSYNC_SSH" "${site}/${f}" "${CDN_SSH_USER}@${CDN_SSH_HOST}:${CDN_REMOTE_ROOT}/html/${f}"
    fi
  done

  prune_host_history
  gc_host_store
  reload_nginx
}

case "$cmd" in
  blobs)
    site="${1:?site directory}"
    [[ -d "$site" ]] || { echo "::error::missing site dir $site"; exit 1; }
    setup_ssh
    remote "mkdir -p '${CDN_REMOTE_ROOT}/html'"
    push_blobs
    echo "[sync-cdn] blobs ok"
    ;;
  flip)
    site="${1:?site directory}"
    [[ -d "$site" ]] || { echo "::error::missing site dir $site"; exit 1; }
    setup_ssh
    flip_manifests
    echo "[sync-cdn] flip ok"
    ;;
  push)
    site="${1:?site directory}"
    [[ -d "$site" ]] || { echo "::error::missing site dir $site"; exit 1; }
    [[ -f "$site/latest/release.json" ]] || { echo "::error::missing $site/latest/release.json"; exit 1; }
    setup_ssh
    remote "mkdir -p '${CDN_REMOTE_ROOT}/html'"
    push_blobs
    flip_manifests
    echo "[sync-cdn] push ok"
    ;;
  rollback)
    setup_ssh
    # A run that failed before its flip has nothing to undo: previous-latest/ is then
    # the release before the live one. No run id (by hand) = always roll back.
    if [[ -n "${GITHUB_RUN_ID:-}" ]] \
      && [[ "$(remote "cat '${CDN_REMOTE_ROOT}/last-flip' 2>/dev/null || true")" != "$GITHUB_RUN_ID" ]]; then
      echo "[sync-cdn] run $GITHUB_RUN_ID did not flip the CDN — nothing to roll back"
      exit 0
    fi
    launcher_rc=0
    launcher_host rollback || launcher_rc=$?
    remote bash -s <<EOF
set -euo pipefail
ROOT='${CDN_REMOTE_ROOT}'
[[ -d "\$ROOT/previous-latest" ]] || { echo "no previous-latest snapshot"; exit 1; }
rm -rf "\$ROOT/html/latest"
mkdir -p "\$ROOT/html/latest"
cp -a "\$ROOT/previous-latest/." "\$ROOT/html/latest/"
rm -f "\$ROOT/last-flip"
EOF
    reload_nginx
    [[ $launcher_rc -eq 0 ]] || { echo "::error::launcher files were not rolled back"; exit "$launcher_rc"; }
    echo "[sync-cdn] rollback ok"
    ;;
  verify-mount)
    setup_ssh
    verify_cdn 0
    ;;
  verify)
    setup_ssh
    verify_cdn 1
    ;;
  *)
    echo "usage: sync-cdn.sh blobs|flip|push <site-dir> | verify|verify-mount | rollback" >&2
    exit 2
    ;;
esac
