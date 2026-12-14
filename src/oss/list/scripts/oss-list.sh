#!/usr/bin/env bash
# List repos already recorded by metrics.sh in the local cache.
#
# Usage: oss-list.sh [--all]
#
# By default only repos whose metrics verdict is OK are printed. --all also
# prints WEAK repos with their first warning. Reads the cache only; never calls
# the GitHub API. State lives under ~/.local/state/oss-skills/scout/metrics
# (OSS_SKILLS_STATE / OSS_SCOUT_CACHE override, matching metrics.sh).
#
# Exit codes: 0 ok, 2 usage.
set -uo pipefail

all=0
for arg in "$@"; do
  case "$arg" in
    --all) all=1 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

state_root="${OSS_SKILLS_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/oss-skills}"
cache_root="${OSS_SCOUT_CACHE:-$state_root/scout}/metrics"
tab=$(printf '\t')

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

rows=0
if [[ -d "$cache_root" ]]; then
  for out in "$cache_root"/*.out; do
    [[ -f "$out" ]] || continue
    rc_file="${out%.out}.rc"
    [[ -f "$rc_file" ]] || continue
    rc=$(tr -d '[:space:]' < "$rc_file" 2>/dev/null || echo "")
    case "$rc" in
      0) verdict="OK" ;;
      3) verdict="WEAK" ;;
      *) verdict="OTHER(${rc:-?})" ;;
    esac
    [[ "$all" -eq 0 && "$verdict" != "OK" ]] && continue

    repo=$(sed -n 's/^repo: //p' "$out" | head -1)
    [[ -n "$repo" ]] || continue
    window=$(sed -n 's/^window: last \([0-9]*\)d.*/\1d/p' "$out" | head -1)
    # v3 output uses external_* fields; v2 used merge_rate / nonbot_*.
    rate=$(sed -n 's/^external_merge_rate: \([^ ]*\).*/\1/p' "$out" | head -1)
    [[ -n "$rate" ]] || rate=$(sed -n 's/^merge_rate: //p' "$out" | head -1)
    rate_num=${rate%%%}
    nonbot=$(sed -n 's/^external_distinct: //p' "$out" | head -1)
    [[ -n "$nonbot" ]] || nonbot=$(sed -n 's/^nonbot_distinct: //p' "$out" | head -1)
    sample=$(sed -n 's/^external_merged: .*sample \([0-9]*\)).*/\1/p' "$out" | head -1)
    [[ -n "$sample" ]] || sample=$(sed -n 's/^sample_merged: \([0-9]*\).*/\1/p' "$out" | head -1)
    bot=$(sed -n 's/^bot_share: \([^ ]*\).*/\1/p' "$out" | head -1)
    top=$(sed -n 's/^top_external_author: //p' "$out" | head -1)
    [[ -n "$top" ]] || top=$(sed -n 's/^top_nonbot_author: //p' "$out" | head -1)
    reason=""
    if [[ "$verdict" != "OK" ]]; then
      reason=$(sed -n '/^  WEAK$/,/^  Weigh/p' "$out" | sed -n 's/^    - //p' | head -1)
    fi

    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$repo" "${rate_num:-0}" "${rate:-?}" "${nonbot:-?}/${sample:-?}" \
      "${bot:-?}" "${top:-?}" "${window:-?}" "$verdict" "$reason" >> "$tmp"
    rows=$((rows + 1))
  done
fi

if [[ "$rows" -eq 0 ]]; then
  echo "no recorded repos in $cache_root"
  exit 0
fi

printf '%-38s %6s %6s %5s %6s %6s  %s\n' REPO RATE NONBOT BOT WINDOW VERDICT TOP_AUTHOR
printf '%s\n' "------------------------------------------------------------------------------------------------"
sort -t "$tab" -k2,2nr "$tmp" | while IFS="$tab" read -r repo rate_num rate nonbot bot top window verdict reason; do
  if [[ "$verdict" == "OK" ]]; then
    printf '%-38s %6s %6s %5s %6s %6s  %s\n' "$repo" "$rate" "$nonbot" "$bot" "$window" "$verdict" "$top"
  else
    printf '%-38s %6s %6s %5s %6s %6s  %s\n' "$repo" "$rate" "$nonbot" "$bot" "$window" "$verdict" "$top"
    [[ -n "$reason" ]] && printf '%-38s %s\n' "" "$reason"
  fi
done
exit 0
