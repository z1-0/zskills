#!/usr/bin/env bash
# Gather a repo's contribution surface and print a verdict.
#
# Usage: scan.sh [--fast] OWNER/REPO
#   --fast skips the bot-comment digest (the slowest step).
#
# Exit codes: 0 GOOD, 1 BLOCKED, 2 usage or probe failure (UNKNOWN), 3 WEAK.
# A probe that fails is reported as UNKNOWN, never as "absent". UNKNOWN never
# yields GOOD, because an unreadable probe can hide a gate.
#
# All gate files, workflow bodies, repo metadata and recent merged PRs come from
# one GraphQL request. The REST contents API needed one call per file and ran
# every workflow body twice. GraphQL also ignores the REST search quota.
#
# Requires bash 3.2+ and gh. Avoids mapfile, `base64 -d` and `xargs -r` so it
# runs on macOS system bash.
set -uo pipefail

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
FILE_PATHS=(
  AGENTS.md
  CLAUDE.md
  CONTRIBUTING.md
  .github/copilot-instructions.md
  .coderabbit.yaml
  .greptile/config.json
  .greptile/rules.md
  greptile.json
  .github/PULL_REQUEST_TEMPLATE.md
)

repo=""
fast=0
for arg in "$@"; do
  case "$arg" in
    --fast) fast=1 ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *)
      if [[ -n "$repo" ]]; then echo "unexpected argument: $arg" >&2; exit 2; fi
      repo="$arg"
      ;;
  esac
done

if [[ -z "$repo" ]]; then
  echo "usage: scan.sh [--fast] OWNER/REPO" >&2
  exit 2
fi
if ! [[ "$repo" =~ $REPO_RE ]]; then
  echo "invalid repo: $repo (expected OWNER/REPO)" >&2
  exit 2
fi

command -v gh >/dev/null || { echo "gh is required" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# is_num: guard arithmetic on possibly-empty or non-numeric values.
is_num() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

hr() { printf '%s\n' "------------------------------------------------------------"; }

# GraphQL call with retries. Rate limits fail immediately; transient transport
# errors get two retries. Returns 2 on failure so callers never read it as data.
api_graphql() {
  local err out attempt
  err=$(mktemp)
  for attempt in 1 2 3; do
    if out=$(gh api graphql "$@" 2>"$err"); then
      rm -f "$err"
      printf '%s' "$out"
      return 0
    fi
    if grep -qiE 'rate limit|secondary rate' "$err"; then
      rm -f "$err"
      return 2
    fi
    [[ $attempt -lt 3 ]] && sleep 1
  done
  rm -f "$err"
  return 2
}

fail_unknown() {
  echo "VERDICT"
  echo "  UNKNOWN"
  echo "    - $1"
  echo "  Re-run when the API is reachable. A missing probe is not a passing probe."
  exit 2
}

# workflow_runs_tests FILE: 0 when the workflow is triggered by PR or push and
# runs a test command. Install lines are dropped so packages named pytest or
# jest do not count as test runs; release-only publish workflows do not count.
workflow_runs_tests() {
  local file="$1"
  if ! grep -qE 'pull_request|pull_request_target' "$file" && \
     ! grep -qE '^[[:space:]]*(on:[[:space:]]*(\[.*)?push|push[[:space:]]*:)' "$file"; then
    return 1
  fi
  grep -vEi '(pip3?|uv pip|python[0-9.]* -m pip|npm|pnpm|yarn|bun|go|cargo|gem|brew|apt-get|apt|choco|winget|apk|dnf|yum|conda|mamba)[[:space:]]+(install|add|get|ci|i)([[:space:]]|$)' "$file" |
    grep -qiE '(^|[[:space:]/;&|])(pytest|py\.test|tox|nox|phpunit|rspec|vitest|jest|ctest|bats)([[:space:]]|$)|(^|[[:space:];&|])(go|cargo|swift|bazel|meson|deno|dotnet|mix)[[:space:]]+test([[:space:]]|$)|cargo[[:space:]]+nextest|(^|[[:space:];&|])(npm|pnpm|yarn|bun)[[:space:]]+(run[[:space:]]+)?test([[:space:]]|$)|node[[:space:]]+--test|(^|[[:space:];&|])(make|just)[[:space:]]+(test|check)([[:space:]]|$)|zig[[:space:]]+build[[:space:]]+test|(^|[[:space:];&|])(mvn|mvnw|gradle|gradlew)[[:space:]].*(test|verify|check)([[:space:]]|$)|xcodebuild[[:space:]].*test([[:space:]]|$)|(run-jobs\.sh|scripts?/[^[:space:]]+|\./[^[:space:]]+)[[:space:]].*test([[:space:]]|$)'
}

# One probe call. GraphQL resolves renamed repos, so a stale owner/name in the
# shortlist still lands on the current repository and reports the old name.
file_fields=""
i=0
for p in "${FILE_PATHS[@]}"; do
  file_fields="$file_fields f$i:object(expression:\"HEAD:$p\"){... on Blob{text byteSize isBinary}}"
  i=$((i + 1))
done

probe_query='query($owner:String!,$name:String!){
  repository(owner:$owner,name:$name){
    nameWithOwner
    stargazerCount
    pushedAt
    isArchived
    primaryLanguage{name}
    defaultBranchRef{name}
    issues(states:OPEN){totalCount}
    openPRs:pullRequests(states:OPEN){totalCount}
    allMerged:pullRequests(states:MERGED){totalCount}
    recentMerged:pullRequests(states:MERGED,first:20,orderBy:{field:UPDATED_AT,direction:DESC}){
      nodes{number createdAt mergedAt author{login __typename}}
    }
    reviewedMerged:pullRequests(states:MERGED,first:8,orderBy:{field:UPDATED_AT,direction:DESC}){
      nodes{
        number createdAt mergedAt author{login __typename}
        reviews(first:20){nodes{author{login __typename} submittedAt}}
        comments(first:20){nodes{author{login __typename} createdAt}}
      }
    }
    vouched:object(expression:"HEAD:VOUCHED.td"){... on Blob{text byteSize isBinary}}
    '"$file_fields"'
    workflows:object(expression:"HEAD:.github/workflows"){
      ... on Tree{entries{name object{... on Blob{text byteSize isBinary}}}}
    }
  }
}'

owner="${repo%/*}"
probe_name="${repo#*/}"

if ! probe=$(api_graphql -f query="$probe_query" -f owner="$owner" -f name="$probe_name"); then
  hr
  echo "repo: $repo"
  fail_unknown "GraphQL repo probe failed (rate-limited, private, missing, or API unreachable)"
fi
printf '%s' "$probe" > "$TMP/probe.json"
if ! jq -e '.data.repository != null' "$TMP/probe.json" >/dev/null 2>&1; then
  hr
  echo "repo: $repo"
  fail_unknown "repos/$repo is unreachable, private, or the API call failed"
fi

canonical=$(jq -r '.data.repository.nameWithOwner // empty' "$TMP/probe.json")
[[ -n "$canonical" ]] || canonical="$repo"

hr
echo "repo: $canonical"
[[ "$canonical" != "$repo" ]] && echo "requested: $repo (now $canonical)"
echo "meta: $(jq -c '.data.repository | {stars:.stargazerCount,open_issues:(.issues.totalCount // 0),pushed:.pushedAt,lang:(.primaryLanguage.name // null),default_branch:(.defaultBranchRef.name // null),archived:.isArchived}' "$TMP/probe.json")"

# Alias lookup for the rubric/policy files fetched above.
file_alias() {
  local want="$1" j=0 fp
  for fp in "${FILE_PATHS[@]}"; do
    if [[ "$fp" == "$want" ]]; then printf 'f%s' "$j"; return 0; fi
    j=$((j + 1))
  done
  return 1
}
file_state() {
  jq -r --arg k "$1" '.data.repository[$k] as $v | if $v == null then "absent" elif ($v.text == null) then "unreadable" else "present" end' "$TMP/probe.json"
}
file_text() {
  jq -r --arg k "$1" '.data.repository[$k].text // ""' "$TMP/probe.json"
}

blockers=()
weak=()
unknowns=()

# Workflow entries from the single probe. A missing workflows directory is a
# real answer. A yml entry whose blob has no readable text is UNKNOWN, not
# absent, because an unreadable workflow can hide a gate.
jq -c '[.data.repository.workflows.entries[]? | select(.name | test("\\.ya?ml$")) | {name, state:(if (.object != null and .object.text != null) then "readable" else "unreadable" end), text:(.object.text // "")}]' \
  "$TMP/probe.json" > "$TMP/workflows.json" 2>/dev/null || fail_unknown "workflow probe parse failed"
wfdir="$TMP/wf"
mkdir -p "$wfdir"
wf_count=$(jq 'length' "$TMP/workflows.json" 2>/dev/null)
is_num "$wf_count" || fail_unknown "workflow probe parse failed"
i=0
while [[ "$i" -lt "$wf_count" ]]; do
  jq -r ".[$i].name" "$TMP/workflows.json" > "$wfdir/$i.name"
  if jq -e ".[$i].state == \"readable\"" "$TMP/workflows.json" >/dev/null 2>&1; then
    jq -j ".[$i].text" "$TMP/workflows.json" > "$wfdir/$i.body"
  fi
  i=$((i + 1))
done

hr
echo "GATES"

if jq -e '.data.repository.vouched != null' "$TMP/probe.json" >/dev/null 2>&1; then
  blockers+=("VOUCHED.td present (vouch-gated repo)")
  echo "  VOUCHED.td: PRESENT"
else
  echo "  VOUCHED.td: absent"
fi

wf_hits=""
i=0
while [[ "$i" -lt "$wf_count" ]]; do
  wf=$(cat "$wfdir/$i.name")
  state=$(jq -r ".[$i].state" "$TMP/workflows.json")
  if printf '%s' "$wf" | grep -qiE 'vouch|slop|spam'; then
    wf_hits="$wf_hits $wf"
  elif [[ "$state" != "readable" ]]; then
    unknowns+=(".github/workflows/$wf body probe failed")
  elif grep -qiE 'unvouched|vouch-check|close.*(spam|slop)' "$wfdir/$i.body"; then
    wf_hits="$wf_hits $wf"
  fi
  i=$((i + 1))
done
if [[ -n "${wf_hits// /}" ]]; then
  blockers+=("vouch/spam gating workflow:$wf_hits")
  echo "  vouch/spam workflow:$wf_hits"
else
  echo "  vouch/spam workflow: none found"
fi

ci="no"
i=0
while [[ "$i" -lt "$wf_count" ]]; do
  wf=$(cat "$wfdir/$i.name")
  state=$(jq -r ".[$i].state" "$TMP/workflows.json")
  if [[ "$state" == "readable" ]] && workflow_runs_tests "$wfdir/$i.body"; then
    ci="yes ($wf)"
    break
  fi
  i=$((i + 1))
done
echo "  tests-in-ci: $ci"
[[ "$ci" == "no" && ${#unknowns[@]} -eq 0 ]] && weak+=("no CI workflow running tests")

hr
echo "RUBRIC"

rubric_present=0
i=0
for f in "${FILE_PATHS[@]}"; do
  state=$(file_state "f$i")
  case "$state" in
    present) printf '  %-40s PRESENT\n' "$f"; rubric_present=$((rubric_present + 1)) ;;
    unreadable) unknowns+=("$f probe failed") ;;
  esac
  i=$((i + 1))
done
[[ $rubric_present -eq 0 ]] && weak+=("no readable rubric file (AGENTS.md / CONTRIBUTING.md / template)")

ban=""
ban_probe_failed=0
for f in CONTRIBUTING.md AGENTS.md .github/copilot-instructions.md; do
  alias=$(file_alias "$f")
  state=$(file_state "$alias")
  if [[ "$state" == "unreadable" ]]; then
    ban_probe_failed=1
    unknowns+=("$f probe failed (AI policy unreadable)")
    continue
  fi
  [[ "$state" != "present" ]] && continue
  if file_text "$alias" | grep -qiE 'no (ai|llm|machine)[- ]generated|do not (use|submit) (ai|llm)|ai contributions? (are|is) (not|prohibited|banned)'; then
    ban="$f"; break
  fi
done
if [[ -n "$ban" ]]; then
  blockers+=("explicit AI ban in $ban")
  echo "  ai-policy: BANNED ($ban)"
elif [[ $ban_probe_failed -eq 1 ]]; then
  echo "  ai-policy: UNKNOWN (could not read the policy files)"
else
  echo "  ai-policy: no explicit ban found"
fi

for f in .github/PULL_REQUEST_TEMPLATE.md AGENTS.md CONTRIBUTING.md; do
  alias=$(file_alias "$f")
  state=$(file_state "$alias")
  [[ "$state" == "unreadable" ]] && unknowns+=("$f probe failed (disclosure unknown)")
  [[ "$state" != "present" ]] && continue
  if file_text "$alias" | grep -qiE 'agent disclosure|ai disclosure|disclose.*(ai|agent)'; then
    echo "  disclosure: REQUIRED (see $f)"; break
  fi
done

hr
echo "SIGNALS"

merged=$(jq -r '.data.repository.allMerged.totalCount // empty' "$TMP/probe.json" 2>/dev/null)
if is_num "$merged"; then
  echo "  merged PRs (all authors): $merged"
else
  unknowns+=("merged PR count probe failed")
  echo "  merged PRs (all authors): UNKNOWN"
fi

open_prs=$(jq -r '.data.repository.openPRs.totalCount // empty' "$TMP/probe.json" 2>/dev/null)
if is_num "$open_prs"; then
  echo "  open PRs: $open_prs (over 500 downgrades)"
  [[ "$open_prs" -gt 500 ]] && weak+=("open PR backlog over 500 (${open_prs} open PRs) - downgrade")
else
  unknowns+=("open PR count probe failed")
  echo "  open PRs: UNKNOWN"
fi

jq -c '.data.repository.recentMerged.nodes // []' "$TMP/probe.json" > "$TMP/recent.json" 2>/dev/null || echo '[]' > "$TMP/recent.json"

# Upper median of hours from open to merge. For an even count this takes the
# higher of the two middle values rather than averaging them.
lat=$(jq -r '
  [ .[] | select(.mergedAt != null and .createdAt != null)
    | (((.mergedAt|fromdate) - (.createdAt|fromdate)) / 3600) ]
  | if length > 0 then (sort | .[length/2|floor] | floor) else empty end' "$TMP/recent.json" 2>/dev/null)
if is_num "$lat"; then
  echo "  median merge hours (recent 20): $lat"
  [[ "$lat" -gt 168 ]] && weak+=("slow merge queue (${lat}h)")
else
  echo "  median merge hours (recent 20): no merged PRs in the window"
  weak+=("no merged PRs in the recent window")
fi

# Closed shop detection: all recent merges from one non-bot account.
authors=$(jq -r '
  [ .[] | select(.mergedAt != null)
    | .author as $a
    | select($a != null)
    | select(($a.__typename // "User") != "Bot")
    | ($a.login // "")
    | select(. != "" and (test("\\[bot\\]$|(^|[-_])bot$|^app/|^dependabot$|^renovate$|^github-actions$|^copilot-swe-agent$"; "i") | not)) ]
  | unique | length' "$TMP/recent.json" 2>/dev/null)
if is_num "$authors"; then
  echo "  distinct non-bot authors among recent merges: $authors"
  [[ "$authors" -le 1 ]] && weak+=("one or fewer non-bot authors among recent merges (closed shop)")
fi

# Maintainer activity: a human other than the PR author must review or comment
# on recent merged PRs before the merge. Bot reviews and authors merging their
# own work do not count.
if jq -e '.data.repository.reviewedMerged != null' "$TMP/probe.json" >/dev/null 2>&1; then
  jq -c '.data.repository.reviewedMerged.nodes // []' "$TMP/probe.json" > "$TMP/reviewed.json" 2>/dev/null || echo '[]' > "$TMP/reviewed.json"
  maint=$(jq -c '
    def isbot:
      ((.__typename // "") == "Bot")
      or ((.login // "") | test("\\[bot\\]$|(^|[-_])bot$|^app/|^dependabot$|^renovate$|^github-actions$|^copilot-swe-agent$|coderabbit|greptile"; "i"));
    [ .[] | select(.mergedAt != null and .createdAt != null)
      | (.author.login // "") as $author
      | (.createdAt) as $created
      | (.mergedAt) as $merged
      | (([ ((.reviews.nodes // [])[] | select(.submittedAt != null)
              | {login:(.author.login // ""), bot:((.author // {}) | isbot), at:.submittedAt}) ]
           + [ ((.comments.nodes // [])[] | select(.createdAt != null)
              | {login:(.author.login // ""), bot:((.author // {}) | isbot), at:.createdAt}) ])
         | map(select(.login != "" and .login != $author and (.bot | not)
                      and ((.at|fromdate) >= ($created|fromdate))
                      and ((.at|fromdate) <= ($merged|fromdate))))
         | map((((.at|fromdate) - ($created|fromdate)) / 3600))
         | if length > 0 then min else null end) as $h
      | {responded: ($h != null), hours: $h}
    ] as $rows
    | ($rows | map(select(.responded))) as $ok
    | {sampled: ($rows | length),
       responded: ($ok | length),
       median: (if ($ok | length) > 0 then ($ok | map(.hours) | sort | .[length/2|floor] | floor) else null end)}
  ' "$TMP/reviewed.json" 2>/dev/null)
  maint_sample=$(printf '%s' "$maint" | jq -r '.sampled // empty' 2>/dev/null)
  maint_responded=$(printf '%s' "$maint" | jq -r '.responded // empty' 2>/dev/null)
  maint_median=$(printf '%s' "$maint" | jq -r '.median // empty' 2>/dev/null)
  if is_num "$maint_sample" && is_num "$maint_responded"; then
    if [[ "$maint_sample" -gt 0 ]]; then
      echo "  human maintainer response on merged PRs: ${maint_responded}/${maint_sample} (recent 8), median first response ${maint_median:-NA}h"
      [[ "$maint_responded" -eq 0 ]] && weak+=("no human maintainer response on recent merged PRs")
      [[ "$maint_responded" -gt 0 && $(( maint_responded * 4 )) -lt "$maint_sample" ]] && weak+=("low human maintainer response on recent merged PRs (${maint_responded}/${maint_sample}, need 25%)")
      if is_num "$maint_median" && [[ "$maint_median" -gt 72 ]]; then
        weak+=("slow human maintainer response (${maint_median}h, need <=72h)")
      fi
    else
      echo "  human maintainer response on merged PRs: no merged PRs sampled"
    fi
  else
    echo "  human maintainer response on merged PRs: UNKNOWN"
  fi
else
  echo "  human maintainer response on merged PRs: UNKNOWN"
fi

# Reviewer identities and the digest still use review/comment endpoints; the
# first five PRs are enough to identify the bots and only run without --fast.
if [[ "$fast" -eq 0 ]]; then
  reviewers=$(jq -r '.[].number' "$TMP/recent.json" 2>/dev/null | head -5 | while read -r n; do
      [[ -z "$n" ]] && continue
      gh api "repos/$canonical/pulls/$n/reviews" --jq '.[].user.login' 2>/dev/null
      gh api "repos/$canonical/pulls/$n/comments" --jq '.[].user.login' 2>/dev/null
    done | sort | uniq -c | sort -rn | head -5)
  echo "  recent reviewers:"
  printf '%s\n' "${reviewers:-    (none found)}" | sed 's/^/    /'
else
  echo "  recent reviewers: (skipped by --fast)"
fi

hr
echo "VERDICT"
if [[ ${#blockers[@]} -gt 0 ]]; then
  echo "  BLOCKED"
  printf '    - %s\n' "${blockers[@]}"
  [[ ${#unknowns[@]} -gt 0 ]] && { echo "  unknown:"; printf '    - %s\n' "${unknowns[@]}"; }
  exit 1
fi
if [[ ${#unknowns[@]} -gt 0 ]]; then
  echo "  UNKNOWN"
  printf '    - %s\n' "${unknowns[@]}"
  echo "  Re-run when the API is reachable. A missing probe is not a passing probe."
  exit 2
fi
if [[ ${#weak[@]} -gt 0 ]]; then
  echo "  WEAK"
  printf '    - %s\n' "${weak[@]}"
  echo "  Ask the user before continuing."
  exit 3
fi
echo "  GOOD"
echo "  Next: pick a bug class in oss-patch (references/bug-classes.md), then hunt instances."

[[ $fast -eq 1 ]] && exit 0

hr
echo "BOT RUBRIC DIGEST (best effort, last 8 PRs)"
jq -r '.[].number' "$TMP/recent.json" 2>/dev/null | head -8 | while read -r n; do
    [[ -z "$n" ]] && continue
    gh api "repos/$canonical/pulls/$n/comments" \
      --jq '.[] | select(.user.login|test("coderabbit|greptile|codex|bot")) | .body' 2>/dev/null
  done | sed 's/<[^>]*>//g' | grep -oE '[A-Z][^.]{25,110}\.' |
  sort | uniq -c | sort -rn | head -12 | sed 's/^/    /'
echo "    (empty means no bot reviews in the recent window)"
