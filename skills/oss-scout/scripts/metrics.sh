#!/usr/bin/env bash
# Rank a repo by recent merge throughput and external author diversity.
#
# Usage: metrics.sh [--days N] [--sample N] OWNER/REPO
#
# Exit codes: 0 OK, 2 usage or probe failure, 3 WEAK (a warning fired).
# A failed probe is UNKNOWN, never a passing metric.
# Requires bash 3.2+, gh, jq.
set -uo pipefail

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
days=90
sample_target=200
repo=""

need_value() {
  if [[ $# -lt 2 ]]; then
    echo "missing value for $1" >&2
    exit 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --days) need_value "$@"; days="$2"; shift 2 ;;
    --sample) need_value "$@"; sample_target="$2"; shift 2 ;;
    -h|--help) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *)
      if [[ -n "$repo" ]]; then echo "unexpected argument: $1" >&2; exit 2; fi
      repo="$1"; shift
      ;;
  esac
done

[[ -n "$repo" ]] || { echo "usage: metrics.sh [--days N] [--sample N] OWNER/REPO" >&2; exit 2; }
[[ "$repo" =~ $REPO_RE ]] || { echo "invalid repo: $repo (expected OWNER/REPO)" >&2; exit 2; }
case "$days" in ''|*[!0-9]*|0) echo "invalid --days: $days" >&2; exit 2 ;; esac
case "$sample_target" in ''|*[!0-9]*|0) echo "invalid --sample: $sample_target" >&2; exit 2 ;; esac

command -v gh >/dev/null || { echo "gh is required" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

# Retry transient TLS/EOF failures; keep the final error as a probe failure.
gh_api() {
  local attempt
  for attempt in 1 2 3; do
    if gh api "$@" 2>/dev/null; then
      return 0
    fi
    [[ $attempt -lt 3 ]] && sleep 1
  done
  return 1
}

since=$(date -u -d "$days days ago" +%F 2>/dev/null || date -u -v-"${days}"d +%F)
hr() { printf '%s\n' "------------------------------------------------------------"; }

hr
echo "repo: $repo"
echo "window: last ${days}d since $since"

merged=$(gh_api "search/issues?q=repo:$repo+type:pr+is:merged+merged:>=$since&per_page=1" --jq '.total_count') || {
  echo "VERDICT"
  echo "  PROBE-FAILED"
  echo "    - merged PR count probe failed; not treating this as a pass"
  exit 2
}
unmerged=$(gh_api "search/issues?q=repo:$repo+type:pr+is:unmerged+closed:>=$since&per_page=1" --jq '.total_count') || {
  echo "VERDICT"
  echo "  PROBE-FAILED"
  echo "    - unmerged closed PR count probe failed; not treating this as a pass"
  exit 2
}
case "$merged" in ''|*[!0-9]*) echo "PROBE-FAILED: bad merged count" >&2; exit 2 ;; esac
case "$unmerged" in ''|*[!0-9]*) echo "PROBE-FAILED: bad unmerged count" >&2; exit 2 ;; esac

open_json=$(gh_api "repos/$repo/pulls?state=open&per_page=100") || {
  echo "VERDICT"
  echo "  PROBE-FAILED"
  echo "    - open PR probe failed; not treating this as a pass"
  exit 2
}
open_count=$(printf '%s' "$open_json" | jq 'length' 2>/dev/null)
case "$open_count" in ''|*[!0-9]*) echo "PROBE-FAILED: bad open PR count" >&2; exit 2 ;; esac
open_display="$open_count"
[[ "$open_count" -ge 100 ]] && open_display="100+"

# Sample recent merged PRs directly. Closed PRs sorted by updated are skewed
# toward the newest closes and miss merges deeper in the window.
pages=$(( (sample_target + 99) / 100 ))
[[ "$pages" -lt 1 ]] && pages=1
[[ "$pages" -gt 3 ]] && pages=3
logins=""
page=1
while [[ "$page" -le "$pages" ]]; do
  part=$(gh_api "search/issues?q=repo:$repo+type:pr+is:merged+merged:>=$since&sort=updated&per_page=100&page=$page") || {
    echo "VERDICT"
    echo "  PROBE-FAILED"
    echo "    - merged PR sample probe failed on page $page; not treating this as a pass"
    exit 2
  }
  part_logins=$(printf '%s' "$part" | jq -r '.items[] | .user.login // empty' 2>/dev/null) || {
    echo "PROBE-FAILED: sample parse failed" >&2
    exit 2
  }
  logins="${logins}${part_logins}"$'\n'
  part_count=$(printf '%s' "$part" | jq -r '.items | length' 2>/dev/null)
  [[ "${part_count:-0}" -lt 100 ]] && break
  page=$((page + 1))
done

all_logins=$(printf '%s' "$logins" | sed '/^$/d')
sample_total=$(printf '%s\n' "$all_logins" | sed '/^$/d' | wc -l | tr -d ' ')
distinct_authors=$(printf '%s\n' "$all_logins" | sed '/^$/d' | sort -u | wc -l | tr -d ' ')

bot_re='\[bot\]$|^app/|^dependabot$|^renovate$'
nonbot_logins=$(printf '%s\n' "$all_logins" | grep -Eiv "$bot_re" || true)
nonbot_count=$(printf '%s\n' "$nonbot_logins" | sed '/^$/d' | wc -l | tr -d ' ')
bot_count=$((sample_total - nonbot_count))
nonbot_distinct=$(printf '%s\n' "$nonbot_logins" | sed '/^$/d' | sort -u | wc -l | tr -d ' ')

top_name=""
top_count=0
if [[ -n "$nonbot_logins" ]]; then
  top_line=$(printf '%s\n' "$nonbot_logins" | sort | uniq -c | sort -rn | head -1)
  top_count=$(printf '%s' "$top_line" | awk '{print $1}')
  top_name=$(printf '%s' "$top_line" | sed 's/^ *[0-9][0-9]* *//')
fi
top_share=0
[[ "$nonbot_count" -gt 0 ]] && top_share=$(( top_count * 100 / nonbot_count ))
bot_share=0
[[ "$sample_total" -gt 0 ]] && bot_share=$(( bot_count * 100 / sample_total ))

rate=$(awk -v m="$merged" -v u="$unmerged" 'BEGIN { if (m + u == 0) printf "0.0"; else printf "%.1f", (m * 100) / (m + u) }')

echo "merged90: $merged"
echo "unmerged_closed90: $unmerged"
echo "merge_rate: ${rate}%"
echo "open_prs: $open_display"
echo "sample_merged: $sample_total (recent merged search pages, within window)"
echo "distinct_authors: $distinct_authors"
echo "nonbot_distinct: $nonbot_distinct"
echo "bot_share: ${bot_share}%"
echo "top_nonbot_author: ${top_name:-none} ${top_count} (${top_share}%)"

weak=()
[[ "$merged" -eq 0 ]] && weak+=("no merged PRs in the last ${days}d")
awk -v r="$rate" 'BEGIN { exit !(r < 50) }' && weak+=("merge rate below 50%")
[[ "$nonbot_distinct" -lt 15 ]] && weak+=("low external author diversity (<15 non-bot authors in sample)")
[[ "$bot_share" -ge 25 ]] && weak+=("bot share >= 25% in recent merged sample")
[[ "$top_share" -gt 60 ]] && weak+=("one non-bot author accounts for >60% of recent merges")
[[ "$open_count" -ge 50 ]] && weak+=("open PR backlog >= 50 (queue saturated)")

hr
echo "VERDICT"
if [[ ${#weak[@]} -gt 0 ]]; then
  echo "  WEAK"
  printf '    - %s\n' "${weak[@]}"
  echo "  Weigh these against domain fit; ask the user before continuing."
  exit 3
fi
echo "  OK"
exit 0
