#!/usr/bin/env bash
# fence-verify.sh - prove the fence works. On Windows (Git Bash/MSYS) this delegates to fence-verify.ps1.
# On Linux (NOT YET VERIFIED on real hardware): sources fence-load.sh in a child shell, runs
# fence_busy, optionally a real task, then checks every process in the run's tree (plus daemons
# matched by FENCE_VERIFY_DAEMON_MATCH) has the fence affinity, and samples per-core load (mpstat).
#
# Usage: fence-verify.sh [seconds] [task command...]
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SECS=${1:-15}; shift || true

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    ps=$(command -v pwsh || command -v powershell)
    args=(-NoProfile -File "$(cygpath -w "$HERE/fence-verify.ps1")" -Seconds "$SECS")
    [ $# -gt 0 ] && args+=(-Task "$*")
    [ -n "${FENCE_VERIFY_DAEMON_MATCH:-}" ] && args+=(-DaemonMatch "$FENCE_VERIFY_DAEMON_MATCH")
    exec "$ps" "${args[@]}"
    ;;
esac

TASK="$*"
bash -c ". '$HERE/fence-load.sh' || exit 1; fence_busy $SECS; ${TASK:-true}; wait" &
ROOT=$!
sleep 3

descendants() { local p=$1 c; echo "$p"; for c in $(pgrep -P "$p"); do descendants "$c"; done; }
pids=$(descendants $ROOT)
[ -n "${FENCE_VERIFY_DAEMON_MATCH:-}" ] && pids="$pids $(pgrep -f "$FENCE_VERIFY_DAEMON_MATCH")"
mask=$(bash "$HERE/fence-pick.sh" | awk '{print $1}')
bad=0; n=0
for p in $pids; do
  m=$(taskset -p "$p" 2>/dev/null | sed 's/.*: *//') || continue
  [ -z "$m" ] && continue
  n=$((n+1))
  if [ $((16#$m)) -ne "$mask" ]; then bad=$((bad+1)); echo "OUTSIDE FENCE: pid $p mask $m ($(ps -o comm= -p "$p"))"; fi
done
if command -v mpstat >/dev/null 2>&1; then mpstat -P ALL 1 10 | grep -E '^Average' ; else echo "(mpstat not installed; skipping per-core sample)"; fi
wait $ROOT
[ $n -eq 0 ] && { echo "FAIL: no processes found"; exit 1; }
[ $bad -gt 0 ] && { echo "FAIL: $bad of $n outside the fence"; exit 1; }
echo "PASS: $n process(es) on mask $mask"
