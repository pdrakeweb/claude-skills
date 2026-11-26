# fence-load.sh - source this at the very top of any load / stress / repeat-under-load script:
#
#     . /path/to/fenced-load/scripts/fence-load.sh || exit 1
#
# It picks the machine's least-preferred physical core inside the allowed pool, fences THIS shell
# process to it, reads the affinity back, and returns non-zero if anything failed (fail closed:
# the script must exit, never run unfenced). Everything the script starts afterwards (busy loops,
# build tools, test runners, their workers) inherits the fence.
#
# Exports:
#   FENCE_MASK    decimal affinity mask           FENCE_CPUS    e.g. "18-19"
#   FENCE_SOURCE  boot-ranking | fallback         FENCE_SIZE    logical CPUs in the fence (2, or 1 without SMT)
#   JAVA_TOOL_OPTIONS  gains -XX:ActiveProcessorCount=$FENCE_SIZE (idempotent)
#   FENCE_GRADLE_ARGS  private daemon registry + short idle timeout; pass to every gradlew call
# Defines:
#   fence_busy <seconds>   one self-ending busy loop per logical CPU in the fence (background jobs)
#
# Works in Git Bash / MSYS2 on Windows (via PowerShell) and on Linux (via taskset).
# Test hooks: FENCED_LOAD_TEST_FAIL_SET=1, FENCED_LOAD_TEST_READBACK=<mask>, FENCED_LOAD_TEST_PICK="<mask> <cpus> <source>".

__fence_here=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)

__fence_fail() { echo "fenced-load: $*. Not running unfenced." >&2; return 1; }

__fence_is_windows() { case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) return 0;; *) return 1;; esac; }

__fence_ps() { if command -v pwsh >/dev/null 2>&1; then pwsh -NoProfile -NonInteractive "$@"; else powershell -NoProfile -NonInteractive "$@"; fi; }

__fence_winpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else echo "$1"; fi; }

__fence_main() {
  local pick mask cpus source size
  if [ -n "${FENCED_LOAD_TEST_PICK:-}" ]; then
    pick=$FENCED_LOAD_TEST_PICK
  elif __fence_is_windows; then
    pick=$(__fence_ps -File "$(__fence_winpath "$__fence_here/fence-pick.ps1")" | tr -d '\r') || { __fence_fail "could not pick a core"; return 1; }
  else
    pick=$(bash "$__fence_here/fence-pick.sh") || { __fence_fail "could not pick a core"; return 1; }
  fi
  read -r mask cpus source <<< "$pick"
  case "$mask" in ''|*[!0-9]*) __fence_fail "bad pick output '$pick'"; return 1;; esac
  [ "$mask" -gt 0 ] || { __fence_fail "empty mask"; return 1; }

  # Count logical CPUs in the mask.
  size=0; local m=$mask; while [ "$m" -gt 0 ]; do size=$((size + (m & 1))); m=$((m >> 1)); done

  local got=""
  if __fence_is_windows; then
    local winpid
    winpid=$(cat /proc/$$/winpid 2>/dev/null) || { __fence_fail "cannot find this shell's Windows PID"; return 1; }
    if [ "${FENCED_LOAD_TEST_FAIL_SET:-}" = 1 ]; then __fence_fail "could not set affinity (test hook)"; return 1; fi
    if [ -z "${FENCED_LOAD_TEST_PICK:-}" ] || [ -z "${FENCED_LOAD_TEST_READBACK:-}" ]; then
      got=$(__fence_ps -Command "\$p=Get-Process -Id $winpid; \$p.ProcessorAffinity=[IntPtr][int64]$mask; \$p.Refresh(); [int64]\$p.ProcessorAffinity" | tr -d '\r') \
        || { __fence_fail "could not set affinity on PID $winpid"; return 1; }
    fi
  else
    if [ "${FENCED_LOAD_TEST_FAIL_SET:-}" = 1 ]; then __fence_fail "could not set affinity (test hook)"; return 1; fi
    command -v taskset >/dev/null 2>&1 || { __fence_fail "taskset not found"; return 1; }
    if [ -z "${FENCED_LOAD_TEST_PICK:-}" ] || [ -z "${FENCED_LOAD_TEST_READBACK:-}" ]; then
      taskset -p "$(printf '%x' "$mask")" $$ >/dev/null || { __fence_fail "taskset failed on PID $$"; return 1; }
      got=$((16#$(taskset -p $$ | sed 's/.*: *//' | tr -d '[:space:]')))
    fi
  fi
  [ -n "${FENCED_LOAD_TEST_READBACK:-}" ] && got=$FENCED_LOAD_TEST_READBACK
  [ "$got" = "$mask" ] || { __fence_fail "affinity read back as '$got', expected $mask"; return 1; }

  export FENCE_MASK=$mask FENCE_CPUS=$cpus FENCE_SOURCE=$source FENCE_SIZE=$size
  local jto=${JAVA_TOOL_OPTIONS:-}
  jto=$(echo "$jto" | sed 's/-XX:ActiveProcessorCount=[0-9]*//g; s/  */ /g; s/^ //; s/ $//')
  export JAVA_TOOL_OPTIONS="${jto:+$jto }-XX:ActiveProcessorCount=$size"
  local reg="${TMPDIR:-/tmp}/fenced-load/gradle-$$"
  mkdir -p "$reg" 2>/dev/null
  __fence_is_windows && reg=$(__fence_winpath "$reg")
  export FENCE_GRADLE_ARGS="-Dorg.gradle.daemon.registry.base=$reg -Dorg.gradle.daemon.idletimeout=60000"
  echo "fenced-load: this run is on CPUs $cpus (mask $mask, from $source)" >&2
  return 0
}

fence_busy() {
  local secs=${1:?usage: fence_busy <seconds>} i
  [ -n "${FENCE_MASK:-}" ] || { echo "fenced-load: fence_busy called before the fence was set" >&2; return 1; }
  for ((i = 0; i < FENCE_SIZE; i++)); do
    ( end=$((SECONDS + secs)); while [ $SECONDS -lt $end ]; do :; done ) &
  done
}

__fence_main
