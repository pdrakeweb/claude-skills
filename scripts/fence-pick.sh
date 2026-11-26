#!/usr/bin/env bash
# fence-pick.sh - pick the fence for load runs on Linux (NOT YET VERIFIED on real hardware;
# the parser is tested against sysfs fixtures only).
#
# Prints "<mask-decimal> <cpulist> <source>", e.g. "786432 18-19 boot-ranking".
# <cpulist> is "a-b" for adjacent siblings, otherwise comma-separated ("3,15"), which taskset -c accepts.
#
# Ranking sources, in order:
#   1. /sys/devices/system/cpu/cpu*/acpi_cppc/highest_perf               (CPPC highest performance)
#   2. /sys/devices/system/cpu/cpufreq/policy*/amd_pstate_prefcore_ranking (amd_pstate preferred core)
# SMT siblings: /sys/devices/system/cpu/cpu*/topology/thread_siblings_list (no SMT -> 1-CPU fence).
#
# Env:
#   FENCE_SYSFS_ROOT   default /sys/devices/system/cpu (tests point it at fixtures)
#   FENCED_LOAD_CONFIG, FENCED_LOAD_POOL, FENCED_LOAD_RESERVED, FENCED_LOAD_FALLBACK (see config example)
set -u
SYS=${FENCE_SYSFS_ROOT:-/sys/devices/system/cpu}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

expand_list() { # "0-3,8" -> "0 1 2 3 8"
  local spec=$1 out="" part a b i
  IFS=',' read -r -a parts <<< "$spec"
  for part in "${parts[@]}"; do
    part=${part// /}
    [ -z "$part" ] && continue
    if [[ $part =~ ^([0-9]+)-([0-9]+)$ ]]; then
      a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
      for ((i=a; i<=b; i++)); do out="$out $i"; done
    elif [[ $part =~ ^[0-9]+$ ]]; then
      out="$out $part"
    else
      echo "fence-pick: bad CPU list '$spec'" >&2; return 1
    fi
  done
  echo $out
}

config_path() {
  if [ -n "${FENCED_LOAD_CONFIG:-}" ]; then echo "$FENCED_LOAD_CONFIG"; return; fi
  local c
  for c in "${XDG_CONFIG_HOME:-$HOME/.config}/fenced-load/fenced-load.conf" "$HOME/.config/fenced-load/fenced-load.conf" "$HERE/../config/fenced-load.conf"; do
    [ -f "$c" ] && { echo "$c"; return; }
  done
}

conf_get() { # key -> value from env FENCED_LOAD_<key>, else config file
  local key=$1 envname="FENCED_LOAD_$1" file
  if [ -n "${!envname:-}" ]; then echo "${!envname}"; return; fi
  file=$(config_path)
  [ -n "$file" ] && [ -f "$file" ] && sed -n "s/^[[:space:]]*$key[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"#]*\).*/\1/p" "$file" | head -1 | tr -d '[:space:]'
}

in_list() { local x=$1; shift; local y; for y in "$@"; do [ "$x" = "$y" ] && return 0; done; return 1; }

# --- CPUs present ---
cpus=()
for d in "$SYS"/cpu[0-9]*; do [ -d "$d" ] && cpus+=("${d##*/cpu}"); done
IFS=$'\n' cpus=($(printf '%s\n' "${cpus[@]}" | sort -n)); unset IFS
[ ${#cpus[@]} -eq 0 ] && { echo "fence-pick: no CPUs under $SYS" >&2; exit 2; }

pool_spec=$(conf_get POOL); [ -z "$pool_spec" ] && pool_spec="${cpus[0]}-${cpus[${#cpus[@]}-1]}"
pool=($(expand_list "$pool_spec")) || exit 2
reserved=($(expand_list "$(conf_get RESERVED)")) || exit 2
fallback=($(expand_list "$(conf_get FALLBACK)")) || exit 2

allowed=()
for c in "${pool[@]}"; do
  in_list "$c" "${cpus[@]}" || continue
  [ ${#reserved[@]} -gt 0 ] && in_list "$c" "${reserved[@]}" && continue
  allowed+=("$c")
done
[ ${#allowed[@]} -eq 0 ] && { echo "fence-pick: no CPU is both in the pool and outside the reserved range; refusing to run unfenced" >&2; exit 3; }

# --- scores ---
declare -A score=()
nscore=0
for c in "${cpus[@]}"; do
  f="$SYS/cpu$c/acpi_cppc/highest_perf"
  if [ -r "$f" ]; then v=$(tr -dc '0-9' < "$f"); [ -n "$v" ] && { score[$c]=$v; nscore=$((nscore+1)); }; fi
done
if [ $nscore -eq 0 ]; then
  for p in "$SYS"/cpufreq/policy*; do
    [ -r "$p/amd_pstate_prefcore_ranking" ] || continue
    v=$(tr -dc '0-9' < "$p/amd_pstate_prefcore_ranking"); [ -z "$v" ] && continue
    for c in $(expand_list "$(cat "$p/affected_cpus" 2>/dev/null | tr ' ' ',')" 2>/dev/null) "${p##*/policy}"; do score[$c]=$v; nscore=$((nscore+1)); done
  done
fi

# --- physical cores from topology ---
declare -A core_of
cores=()
for c in "${cpus[@]}"; do
  sib_file="$SYS/cpu$c/topology/thread_siblings_list"
  if [ -r "$sib_file" ]; then sibs=$(expand_list "$(cat "$sib_file")") || sibs=$c; else sibs=$c; fi
  key=$(echo $sibs | tr ' ' ',')
  if [ -z "${core_of[$key]:-}" ]; then core_of[$key]=1; cores+=("$key"); fi
done

fmt() { # "18,19" -> "18-19" if adjacent pair, single "5" -> "5-5"
  local IFS=','; local a=($1)
  if [ ${#a[@]} -eq 1 ]; then echo "${a[0]}-${a[0]}"
  elif [ ${#a[@]} -eq 2 ] && [ $((a[1]-a[0])) -eq 1 ]; then echo "${a[0]}-${a[1]}"
  else echo "$1"; fi
}
mask_of() { local IFS=','; local m=0 c; for c in $1; do [ "$c" -gt 63 ] && { echo "fence-pick: CPU $c > 63 not supported in mask output" >&2; return 1; }; m=$((m | (1<<c))); done; echo $m; }

best=""; best_score=""; best_first=-1
# Partial data is not trusted: every allowed CPU must have a score, otherwise use the fallback.
complete=1
[ $nscore -eq 0 ] && complete=0
for c in "${allowed[@]}"; do [ -n "${score[$c]:-}" ] || complete=0; done
if [ $complete -eq 1 ]; then
  for key in "${cores[@]}"; do
    ok=1; s=-1
    IFS=',' read -r -a members <<< "$key"
    for c in "${members[@]}"; do
      in_list "$c" "${allowed[@]}" || { ok=0; break; }
      [ -n "${score[$c]:-}" ] || { ok=0; break; }
      [ "${score[$c]}" -gt "$s" ] && s=${score[$c]}
    done
    [ $ok -eq 1 ] || continue
    first=${members[0]}
    if [ -z "$best" ] || [ "$s" -lt "$best_score" ] || { [ "$s" -eq "$best_score" ] && [ "$first" -gt "$best_first" ]; }; then
      best=$key; best_score=$s; best_first=$first
    fi
  done
fi

if [ -n "$best" ]; then
  echo "$(mask_of "$best") $(fmt "$best") boot-ranking"; exit 0
fi

# --- fallback: configured pair if fully allowed, else highest-numbered allowed core ---
fb=""
if [ ${#fallback[@]} -gt 0 ]; then
  okfb=1; for c in "${fallback[@]}"; do in_list "$c" "${allowed[@]}" || okfb=0; done
  [ $okfb -eq 1 ] && fb=$(IFS=','; echo "${fallback[*]}")
fi
if [ -z "$fb" ]; then
  for key in "${cores[@]}"; do
    ok=1; IFS=',' read -r -a members <<< "$key"
    for c in "${members[@]}"; do in_list "$c" "${allowed[@]}" || ok=0; done
    [ $ok -eq 1 ] && fb=$key
  done
fi
[ -z "$fb" ] && { echo "fence-pick: no whole physical core is allowed; refusing to run unfenced" >&2; exit 3; }
echo "$(mask_of "$fb") $(fmt "$fb") fallback"
