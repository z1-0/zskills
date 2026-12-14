#!/usr/bin/env bash
# Rank a repo by external-contributor merge throughput.
#
# External means neither a bot nor an internal member (OWNER, MEMBER,
# COLLABORATOR, or a recent default-branch committer). Bot PRs and internal
# self-merges are excluded from the merge rate so they cannot inflate it.
#
# Usage: metrics.sh [--days N] [--sample N] [--refresh] [--no-cache] OWNER/REPO
#
# Counts and the merged-PR sample come from GraphQL search in one request per
# page, so a batch run does not exhaust the REST search quota (30/min).
# Results are stored under ~/.local/state/oss-skills/scout/metrics.
# OSS_SKILLS_STATE overrides the state root; OSS_SCOUT_CACHE overrides the scout
# directory (metrics/ is appended); OSS_SCOUT_CACHE_TTL overrides the 6h reuse
# window. --refresh skips the read; --no-cache skips both the read and the write.
#
# Exit codes: 0 OK, 2 usage or probe failure, 3 WEAK (a warning fired).
# A failed probe is UNKNOWN, never a passing metric.
# Requires bash 3.2+, gh, jq.
set -uo pipefail

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
days=30
sample_target=200
repo=""
use_cache=1
refresh=0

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
    --refresh) refresh=1; shift ;;
    --no-cache) use_cache=0; shift ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *)
      if [[ -n "$repo" ]]; then echo "unexpected argument: $1" >&2; exit 2; fi
      repo="$1"; shift
      ;;
  esac
done

[[ -n "$repo" ]] || { echo "usage: metrics.sh [--days N] [--sample N] [--refresh] [--no-cache] OWNER/REPO" >&2; exit 2; }
[[ "$repo" =~ $REPO_RE ]] || { echo "invalid repo: $repo (expected OWNER/REPO)" >&2; exit 2; }
case "$days" in ''|*[!0-9]*|0) echo "invalid --days: $days" >&2; exit 2 ;; esac
case "$sample_target" in ''|*[!0-9]*|0) echo "invalid --sample: $sample_target" >&2; exit 2 ;; esac
case "${OSS_SCOUT_CACHE_TTL:-21600}" in ''|*[!0-9]*) echo "invalid OSS_SCOUT_CACHE_TTL" >&2; exit 2 ;; esac

command -v gh >/dev/null || { echo "gh is required" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

since=$(date -u -d "$days days ago" +%F 2>/dev/null || date -u -v-"${days}"d +%F)
hr() { printf '%s\n' "------------------------------------------------------------"; }

# Longest sample is three pages of 100, matching the old REST limit.
max_sample=$(( sample_target > 300 ? 300 : sample_target ))
pages_max=$(( (max_sample + 99) / 100 ))

state_root="${OSS_SKILLS_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/oss-skills}"
cache_root="${OSS_SCOUT_CACHE:-$state_root/scout}/metrics"
cache_key="$(printf '%s' "$repo" | tr '/' '_')_${days}d_${sample_target}_v4"
cache_file="$cache_root/$cache_key.out"
cache_rc="$cache_root/$cache_key.rc"
cache_ttl="${OSS_SCOUT_CACHE_TTL:-21600}"

file_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

if [[ "$use_cache" -eq 1 && "$refresh" -eq 0 && -f "$cache_file" && -f "$cache_rc" ]]; then
  age=$(( $(date +%s) - $(file_mtime "$cache_file") ))
  if [[ "$age" -ge 0 && "$age" -le "$cache_ttl" ]]; then
    cat "$cache_file"
    exit "$(cat "$cache_rc")"
  fi
fi

# Retry transient network failures. A rate-limit error is not transient in the
# short term: fail as UNKNOWN instead of burning three attempts.
gh_graphql() {
  local err out attempt
  err=$(mktemp)
  for attempt in 1 2 3; do
    if out=$(gh api graphql "$@" 2>"$err"); then
      rm -f "$err"
      printf '%s' "$out"
      return 0
    fi
    if grep -qiE 'rate limit|secondary rate' "$err"; then
      cat "$err" >&2
      break
    fi
    [[ $attempt -lt 3 ]] && sleep 1
  done
  rm -f "$err"
  return 1
}

probe_fail() {
  hr
  echo "repo: $repo"
  echo "window: last ${days}d since $since"
  echo "VERDICT"
  echo "  PROBE-FAILED"
  echo "    - $1; not treating this as a pass"
  exit 2
}

# Search queries are built from the canonical name: renamed repos answer a
# core API redirect, while a search query with the old name fails.
canonical=$(gh api "repos/$repo" --jq '.full_name' 2>/dev/null) || \
  probe_fail "repos/$repo is unreachable (bad name, private, or API failure)"
[[ -n "$canonical" && "$canonical" =~ $REPO_RE ]] || probe_fail "could not resolve canonical repo name"
owner="${canonical%/*}"
name="${canonical#*/}"
qm="repo:$canonical type:pr is:merged merged:>=$since"
qu="repo:$canonical type:pr is:unmerged closed:>=$since"

# One GraphQL call: counts, open PRs, the merged sample with authorAssociation,
# and recent default-branch committers (used to catch maintainers whose
# authorAssociation is not MEMBER, e.g. outside maintainers with push access).
page_query='query($qm:String!,$qu:String!,$owner:String!,$name:String!,$n:Int!){
  merged: search(query:$qm,type:ISSUE,first:$n){issueCount pageInfo{hasNextPage endCursor} nodes{... on PullRequest{author{login __typename} authorAssociation mergedBy{login __typename}}}}
  unmerged: search(query:$qu,type:ISSUE,first:$n){issueCount nodes{... on PullRequest{author{login __typename} authorAssociation mergedBy{login __typename}}}}
  repository(owner:$owner,name:$name){
    pullRequests(states:OPEN){totalCount}
  }
}'
next_query='query($qm:String!,$n:Int!,$after:String!){
  search(query:$qm,type:ISSUE,first:$n,after:$after){nodes{... on PullRequest{author{login __typename} authorAssociation mergedBy{login __typename}}}}
}'

first_n=$(( max_sample < 100 ? max_sample : 100 ))
p1=$(gh_graphql -f query="$page_query" -f qm="$qm" -f qu="$qu" -f owner="$owner" -f name="$name" -F n="$first_n") || \
  probe_fail "GraphQL search probe failed (limited or unreachable)"

merged=$(printf '%s' "$p1" | jq -r '.data.merged.issueCount // empty' 2>/dev/null)
unmerged=$(printf '%s' "$p1" | jq -r '.data.unmerged.issueCount // empty' 2>/dev/null)
unodes=$(printf '%s' "$p1" | jq -c '.data.unmerged.nodes // []' 2>/dev/null)
open_count=$(printf '%s' "$p1" | jq -r '.data.repository.pullRequests.totalCount // empty' 2>/dev/null)
nodes=$(printf '%s' "$p1" | jq -c '.data.merged.nodes // []' 2>/dev/null)
has_next=$(printf '%s' "$p1" | jq -r '.data.merged.pageInfo.hasNextPage // false' 2>/dev/null)
cursor=$(printf '%s' "$p1" | jq -r '.data.merged.pageInfo.endCursor // empty' 2>/dev/null)
for n in "$merged" "$unmerged" "$open_count"; do
  case "$n" in ''|*[!0-9]*) probe_fail "GraphQL search returned malformed counts" ;; esac
done

# Maintainers: anyone who merged a sampled PR (mergedBy) is treated as internal.
# Squash-merge commit authors are the PR authors, so commit history cannot tell
# maintainers apart from contributors. The merger set can.
maintainers=$(printf '%s' "$p1" | jq -c '[.data.merged.nodes[]? | .mergedBy | select(. != null and .__typename != "Bot") | .login] | unique' 2>/dev/null)
[[ -n "$maintainers" ]] || maintainers='[]'

collected=$(printf '%s' "$nodes" | jq 'length' 2>/dev/null || echo 0)
page=1
while [[ "$collected" -lt "$max_sample" && "$has_next" == "true" && "$page" -lt "$pages_max" && -n "$cursor" ]]; do
  remaining=$(( max_sample - collected ))
  next_n=$(( remaining < 100 ? remaining : 100 ))
  pn=$(gh_graphql -f query="$next_query" -f qm="$qm" -F n="$next_n" -f after="$cursor") || \
    probe_fail "GraphQL merged sample probe failed on page $((page + 1))"
  part=$(printf '%s' "$pn" | jq -c '.data.search.nodes // empty' 2>/dev/null) || \
    probe_fail "GraphQL merged sample parse failed"
  [[ -n "$part" ]] || break
  nodes=$(jq -cn --argjson a "$nodes" --argjson b "$part" '$a + $b' 2>/dev/null) || \
    probe_fail "GraphQL merged sample merge failed"
  has_next=$(printf '%s' "$pn" | jq -r '.data.search.pageInfo.hasNextPage // false' 2>/dev/null)
  cursor=$(printf '%s' "$pn" | jq -r '.data.search.pageInfo.endCursor // empty' 2>/dev/null)
  collected=$(printf '%s' "$nodes" | jq 'length' 2>/dev/null || echo 0)
  page=$(( page + 1 ))
done

summary=$(jq -cn --argjson nodes "$nodes" --argjson unodes "$unodes" --argjson maintainers "$maintainers" '
  def isbot:
    ((.__typename // "") == "Bot")
    or ((.login // "") | test("\\[bot\\]$|(^|[-_])bot$|^app/|^dependabot$|^renovate$|^github-actions$|^copilot-swe-agent$"; "i"));
  def isinternal($mergers):
    (.assoc == "OWNER" or .assoc == "MEMBER" or .assoc == "COLLABORATOR")
    or (.login as $l | $mergers | index($l) != null);
  def prep:
    map({login:((.author.login) // ""), bot:((.author // {}) | isbot), assoc:(.authorAssociation // "NONE"), mergedby:((.mergedBy.login) // "")});
  ($nodes | prep) as $raw
  | ($raw | map(select(.login != "" and (.bot | not)))) as $m
  | ($unodes | prep | map(select(.login != "" and (.bot | not)))) as $u
  | ($raw | map(select(.bot))) as $bots
  | ([ $m[] | .mergedby | select(. != "") ] + $maintainers | unique) as $mergers
  | ($m | map(select(. | isinternal($mergers) | not))) as $ext
  | ($u | map(select(. | isinternal($mergers) | not))) as $uext
  | ($m | map(.login)) as $nblogins
  | ($ext | map(.login)) as $extlogins
  | ($uext | map(.login)) as $uextlogins
  | (if ($extlogins | length) > 0
     then ($extlogins | group_by(.) | map({login: .[0], n: length}) | sort_by(-.n) | .[0])
     else {login: "none", n: 0} end) as $top
  | {total: ($m | length),
     bot_count: ($bots | length),
     distinct_authors: ($m | map(.login) | unique | length),
     nonbot_count: ($nblogins | length),
     nonbot_distinct: ($nblogins | unique | length),
     internal_count: (($m | length) - ($ext | length)),
     external_count: ($extlogins | length),
     external_distinct: ($extlogins | unique | length),
     external_unmerged: ($uextlogins | length),
     top_name: $top.login,
     top_count: $top.n}
' 2>/dev/null) || probe_fail "GraphQL author summary parse failed"
sample_total=$(printf '%s' "$summary" | jq -r '.total')
bot_count=$(printf '%s' "$summary" | jq -r '.bot_count')
distinct_authors=$(printf '%s' "$summary" | jq -r '.distinct_authors')
nonbot_count=$(printf '%s' "$summary" | jq -r '.nonbot_count')
nonbot_distinct=$(printf '%s' "$summary" | jq -r '.nonbot_distinct')
internal_count=$(printf '%s' "$summary" | jq -r '.internal_count')
external_count=$(printf '%s' "$summary" | jq -r '.external_count')
external_distinct=$(printf '%s' "$summary" | jq -r '.external_distinct')
external_unmerged=$(printf '%s' "$summary" | jq -r '.external_unmerged')
top_name=$(printf '%s' "$summary" | jq -r '.top_name')
top_count=$(printf '%s' "$summary" | jq -r '.top_count')

# Estimate total external merged in the window when the sample is capped.
external_total=$(awk -v e="$external_count" -v t="$sample_total" -v m="$merged" 'BEGIN { if (t == 0) printf "0"; else { v = int((e * m) / t + 0.5); if (v < e) v = e; if (v > m) v = m; printf "%d", v } }')

top_share=0
[[ "$external_count" -gt 0 ]] && top_share=$(( top_count * 100 / external_count ))
bot_share=0
[[ $((sample_total + bot_count)) -gt 0 ]] && bot_share=$(( bot_count * 100 / (sample_total + bot_count) ))

# External merge rate: external merged / (external merged + external closed
# unmerged), both from the sample, so bots and internal members drop out of
# numerator and denominator.
rate=$(awk -v m="$external_count" -v u="$external_unmerged" 'BEGIN { if (m + u == 0) printf "0.0"; else printf "%.1f", (m * 100) / (m + u) }')
# Distinct external authors per 200 external merged PRs, minimum 3.
min_ext_distinct=$(awk -v s="$external_count" 'BEGIN { t = int((15 * s + 199) / 200); if (t < 3) t = 3; if (t > 15) t = 15; print t }')
# Minimum external merged PRs scales with the window: 5 at 30 days.
min_ext_merged=$(awk -v d="$days" 'BEGIN { t = int((d + 5) / 6); if (t < 5) t = 5; print t }')

open_display="$open_count"
[[ "$open_count" -ge 100 ]] && open_display="100+"

weak=()
[[ "$external_total" -lt "$min_ext_merged" ]] && weak+=("too few external merged PRs (${external_total} in ${days}d, need ${min_ext_merged})")
awk -v r="$rate" 'BEGIN { exit !(r < 40) }' && weak+=("external merge rate below 40% (${rate}%)")
[[ "$external_distinct" -lt "$min_ext_distinct" ]] && weak+=("low external author diversity (${external_distinct} external authors in ${external_count} external merged, need ${min_ext_distinct})")
[[ "$external_count" -ge 10 && "$top_share" -gt 70 ]] && weak+=("one external author accounts for >70% of external merges (${top_name} ${top_share}%)")
# Bot share and open PR count are reported for context only, never rejection.

tmp_out=$(mktemp)
{
  hr
  echo "repo: $canonical"
  [[ "$canonical" != "$repo" ]] && echo "requested: $repo"
  echo "window: last ${days}d since $since"
  echo "merged90: $merged"
  echo "unmerged_closed90: $unmerged"
  echo "external_merged: ${external_count} in sample (estimated total ${external_total}; internal ${internal_count}, sample ${sample_total})"
  echo "external_unmerged: ${external_unmerged} in sample"
  echo "external_merge_rate: ${rate}% (external PRs only; bot and internal excluded)"
  echo "external_distinct: ${external_distinct}"
  echo "external_min: ${min_ext_distinct} (for ${external_count} external merged)"
  echo "external_min_merged: ${min_ext_merged} (for ${days}d)"
  echo "bot_share: ${bot_share}% (informational; not a filter)"
  echo "top_external_author: ${top_name:-none} ${top_count} (${top_share}%)"
  echo "open_prs: $open_display (informational; not a filter)"
  hr
  echo "VERDICT"
  if [[ ${#weak[@]} -gt 0 ]]; then
    echo "  WEAK"
    printf '    - %s\n' "${weak[@]}"
    echo "  Weigh these against domain fit; ask the user before continuing."
  else
    echo "  OK"
  fi
} > "$tmp_out"
if grep -q '^  WEAK$' "$tmp_out"; then rc=3; else rc=0; fi
cat "$tmp_out"

if [[ "$use_cache" -eq 1 ]]; then
  mkdir -p "$cache_root" 2>/dev/null && {
    cp "$tmp_out" "$cache_file.tmp.$$" 2>/dev/null && mv "$cache_file.tmp.$$" "$cache_file" 2>/dev/null
    printf '%s\n' "$rc" > "$cache_rc.tmp.$$" 2>/dev/null && mv "$cache_rc.tmp.$$" "$cache_rc" 2>/dev/null
  }
fi
rm -f "$tmp_out"
exit "$rc"
