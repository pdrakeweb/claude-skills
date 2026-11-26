#!/usr/bin/env bash
# fence-pick.test.sh - tests for the Linux picker against generated sysfs fixtures.
# Run: bash tests/fence-pick.test.sh     (exit code = number of failures)
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PICK="$HERE/../scripts/fence-pick.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
unset FENCED_LOAD_POOL FENCED_LOAD_RESERVED FENCED_LOAD_FALLBACK
export FENCED_LOAD_CONFIG="$TMP/none.conf"

check() { # name expected actual
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  ok   $1"; else fail=$((fail+1)); echo "  FAIL $1: expected '$2', got '$3'"; fi
}

# mk <dir> <cpu:siblings:perf>...   perf "-" = no file, "x" = malformed
mk() {
  local d=$1; shift; rm -rf "$d"; mkdir -p "$d"
  local spec cpu sib perf
  for spec in "$@"; do
    IFS=: read -r cpu sib perf <<< "$spec"
    mkdir -p "$d/cpu$cpu/topology" "$d/cpu$cpu/acpi_cppc"
    echo "$sib" > "$d/cpu$cpu/topology/thread_siblings_list"
    case "$perf" in -) ;; x) echo "n/a" > "$d/cpu$cpu/acpi_cppc/highest_perf";; *) echo "$perf" > "$d/cpu$cpu/acpi_cppc/highest_perf";; esac
  done
}

echo 'Linux picker (sysfs fixtures)'
# 8 CPUs, siblings NOT adjacent: (0,4) (1,5) (2,6) (3,7), like many Intel/AMD Linux layouts.
mk "$TMP/a" 0:0,4:200 1:1,5:180 2:2,6:150 3:3,7:190 4:0,4:200 5:1,5:180 6:2,6:150 7:3,7:190
check 'non-adjacent siblings: weakest core 2+6' "68 2,6 boot-ranking" "$(FENCE_SYSFS_ROOT=$TMP/a bash "$PICK")"
check 'pool excludes core 2+6 -> next weakest 1+5' "34 1-5 boot-ranking" "$(FENCE_SYSFS_ROOT=$TMP/a FENCED_LOAD_POOL=0,1,3,4,5,7 bash "$PICK" | sed 's/1,5/1-5/')"
check 'reserved never used' "136 3,7 boot-ranking" "$(FENCE_SYSFS_ROOT=$TMP/a FENCED_LOAD_RESERVED=0-2,4-6 bash "$PICK")"

# Adjacent pairs with a tie: (0,1)=100 (2,3)=100 -> higher-numbered pair.
mk "$TMP/b" 0:0-1:100 1:0-1:100 2:2-3:100 3:2-3:100
check 'tie goes to the higher-numbered pair' "12 2-3 boot-ranking" "$(FENCE_SYSFS_ROOT=$TMP/b bash "$PICK")"

# Missing CPU in the pool -> fallback.
mk "$TMP/c" 0:0-1:100 1:0-1:100 2:2-3:90 3:2-3:-
check 'missing score -> configured fallback' "3 0-1 fallback" "$(FENCE_SYSFS_ROOT=$TMP/c FENCED_LOAD_FALLBACK=0-1 bash "$PICK")"

# Malformed -> fallback (no fallback configured -> highest-numbered allowed core).
mk "$TMP/d" 0:0-1:x 1:0-1:x 2:2-3:x 3:2-3:x
check 'malformed -> highest allowed core, still a fence' "12 2-3 fallback" "$(FENCE_SYSFS_ROOT=$TMP/d bash "$PICK")"

# No SMT: each CPU is its own core.
mk "$TMP/e" 0:0:120 1:1:110 2:2:130 3:3:110
check 'no SMT -> one CPU, tie to higher number' "8 3-3 boot-ranking" "$(FENCE_SYSFS_ROOT=$TMP/e bash "$PICK")"

# amd_pstate prefcore ranking when acpi_cppc is absent.
mk "$TMP/f" 0:0-1:- 1:0-1:- 2:2-3:- 3:2-3:-
for p in 0 1 2 3; do mkdir -p "$TMP/f/cpufreq/policy$p"; echo $p > "$TMP/f/cpufreq/policy$p/affected_cpus"; done
echo 236 > "$TMP/f/cpufreq/policy0/amd_pstate_prefcore_ranking"; echo 236 > "$TMP/f/cpufreq/policy1/amd_pstate_prefcore_ranking"
echo 166 > "$TMP/f/cpufreq/policy2/amd_pstate_prefcore_ranking"; echo 166 > "$TMP/f/cpufreq/policy3/amd_pstate_prefcore_ranking"
check 'amd_pstate_prefcore_ranking used when CPPC absent' "12 2-3 boot-ranking" "$(FENCE_SYSFS_ROOT=$TMP/f bash "$PICK")"

# Pool entirely reserved -> refuses (non-zero exit, no output).
out=$(FENCE_SYSFS_ROOT=$TMP/a FENCED_LOAD_POOL=0-3 FENCED_LOAD_RESERVED=0-7 bash "$PICK" 2>/dev/null); rc=$?
check 'pool fully reserved -> refuses to pick' "3:" "$rc:$out"

echo; echo "$pass passed, $fail failed"
exit $fail
