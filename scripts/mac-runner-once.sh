#!/usr/bin/env bash
# Run a release, or the Qt kits build, with this Mac doing the macOS jobs; leave no trace.
#
#   scripts/mac-runner-once.sh v1.2.3 [COMPONENTS]   start a release (default: all)
#   scripts/mac-runner-once.sh --qt COMMIT           qtclient/Qt5 kits of that commit (kept if published)
#   scripts/mac-runner-once.sh --run URL             serve a run started this way before
#
# For when GitHub has no free macOS machine. The run asks for a random one-time label,
# and each macOS job of it gets a just-in-time runner here, which GitHub removes after that
# one job. No setting or variable changes: every other run stays on GitHub's machines.
# Starting a release cancels one in progress, as always.
#
# Everything lives in a temporary folder, HOME included: checkouts, caches, registry
# logins and the signing keychain never touch the user's own. Needs `gh` logged in as an
# admin of the repository, plus Xcode and Homebrew.
set -euo pipefail

REPO=idleot/release WORKFLOW=release.yml BRANCH=main RUN="" INPUTS=()
case "${1:-}" in
  --run)
    [[ "${2:-}" =~ ^https://github.com/([^/]+/[^/]+)/actions/runs/([0-9]+) ]] || { echo "--run needs the run's URL" >&2; exit 2; }
    REPO="${BASH_REMATCH[1]}" RUN="${BASH_REMATCH[2]}" ;;
  --qt)
    REPO=qtclient/Qt5 WORKFLOW=qtclient-kits.yml BRANCH=master
    INPUTS=(-f "inputs[commit]=$(gh api "repos/$REPO/commits/${2:?--qt needs a commit}" --jq .sha)") ;;
  ""|-*) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  *) INPUTS=(-f "inputs[ref]=$1" -f "inputs[components]=${2:-all}") ;;
esac
[[ "$(uname -sm)" == "Darwin arm64" ]] || { echo "needs an Apple silicon Mac" >&2; exit 1; }

log() { echo "[mac-once] $(date +%T) $*"; }

ROOT="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/mac-once.XXXXXX")" && pwd -P)"
RUNNER_ID="" PID=""

# Runner listener, its worker and whatever the job started.
kill_tree() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child" "${2:--TERM}"; done
  kill "${2:--TERM}" "$1" 2>/dev/null || true
}

end_runner() {
  if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
    kill_tree "$PID"
    sleep 3
    kill_tree "$PID" -KILL
  fi
  PID=""
  # Already gone after a job; still registered when none came.
  [[ -z "$RUNNER_ID" ]] || gh api -X DELETE "repos/$REPO/actions/runners/$RUNNER_ID" >/dev/null 2>&1 || true
  RUNNER_ID=""
}

cleanup() {
  local status=$?
  trap - EXIT INT TERM HUP
  end_runner
  chmod -R u+w "$ROOT" 2>/dev/null || true
  rm -rf "$ROOT"
  log "cleaned up"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

run_status() {
  gh api "repos/$REPO/actions/runs/$RUN" --jq '"\(.status) \(.conclusion)"' 2>/dev/null || true
}

# One job on one just-in-time runner. A clean environment: the job sees none of the
# shell's variables or tokens. Homebrew may add a missing tool, not upgrade the user's.
serve() {
  local label="$1" dir="$ROOT/$2" jit
  mkdir -p "$dir/runner" "$dir/tmp" "$dir/home/Library/Preferences" "$dir/home/Library/Keychains"
  tar -xzf "$ROOT/runner.tgz" -C "$dir/runner"
  read -r RUNNER_ID jit < <(gh api -X POST "repos/$REPO/actions/runners/generate-jitconfig" \
    -f name="$label-$2" -F runner_group_id=1 -f "labels[]=$label" \
    -f work_folder=_work --jq '"\(.runner.id) \(.encoded_jit_config)"')
  (cd "$dir/runner" && exec env -i \
    HOME="$dir/home" TMPDIR="$dir/tmp/" USER="$USER" LOGNAME="$USER" SHELL=/bin/bash LANG=en_US.UTF-8 \
    PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin \
    HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 HOMEBREW_NO_INSTALL_CLEANUP=1 \
    ACTIONS_RUNNER_INPUT_JITCONFIG="$jit" \
    caffeinate -is ./run.sh) >"$dir/log" 2>&1 &
  PID=$!
  while kill -0 "$PID" 2>/dev/null; do
    # The run was cancelled before the runner got its job.
    if ! grep -q "Running job:" "$dir/log" && [[ "$(run_status)" == completed* ]]; then break; fi
    sleep 5
  done
  grep -oE "Running job:.*|completed with result:.*" "$dir/log" || tail -20 "$dir/log" >&2
  end_runner
  chmod -R u+w "$dir" 2>/dev/null || true
  rm -rf "$dir"
}

read -r VERSION URL DIGEST < <(gh api repos/actions/runner/releases/latest --jq \
  ".tag_name as \$v | .assets[] | select(.name|test(\"osx-arm64-[0-9.]+[.]tar[.]gz\$\")) | \"\\(\$v) \\(.browser_download_url) \\(.digest)\"")
log "runner $VERSION"
curl -fsSL --retry 3 -o "$ROOT/runner.tgz" "$URL"
[[ "sha256:$(shasum -a 256 "$ROOT/runner.tgz" | cut -d' ' -f1)" == "$DIGEST" ]] || { echo "runner checksum mismatch" >&2; exit 1; }

if [[ -z "$RUN" ]]; then
  label="mac-once-$(uuidgen | tr 'A-F' 'a-f' | cut -c1-8)"
  RUN="$(gh api -X POST "repos/$REPO/actions/workflows/$WORKFLOW/dispatches" \
    -f "ref=$BRANCH" -F return_run_details=true "${INPUTS[@]}" \
    -f "inputs[macos_runner]=$label" --jq .workflow_run_id)"
fi
log "run https://github.com/$REPO/actions/runs/$RUN"

n=0
while :; do
  waiting="$(gh api "repos/$REPO/actions/runs/$RUN/jobs?per_page=100" --jq \
    '[.jobs[] | select(.status == "queued") | .labels[] | select(startswith("mac-once-"))][0] // empty' 2>/dev/null || true)"
  if [[ -n "$waiting" ]]; then
    n=$((n + 1))
    log "macOS job waiting: starting runner $n"
    serve "$waiting" "$n"
    continue
  fi
  status="$(run_status)"
  [[ "$status" == completed* ]] && break
  sleep 10
done
log "run $status"
[[ "$status" == "completed success" ]]
