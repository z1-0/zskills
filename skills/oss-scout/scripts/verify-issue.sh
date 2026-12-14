#!/usr/bin/env bash
# Check whether an issue is still open for an outside contributor to claim.
#
# Usage: verify-issue.sh OWNER/REPO ISSUE_NUMBER
#
# Checks the three conditions from oss-scout:
#   1. open, with no assignee
#   2. no non-bot comment claims the work
#   3. no open PR cross-references the issue
# Uses core REST endpoints and pagination, never the 30/min search quota.
#
# Exit codes: 0 CLAIMABLE, 1 BLOCKED (already taken/closed), 2 UNKNOWN (probe failed),
# 2 also covers usage errors.
# Requires bash 3.2+, gh, jq.
set -uo pipefail

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'

if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
  sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
fi
if [[ $# -ne 2 ]]; then
  echo "usage: verify-issue.sh OWNER/REPO ISSUE_NUMBER" >&2
  exit 2
fi

repo="$1"
num="$2"
[[ "$repo" =~ $REPO_RE ]] || { echo "invalid repo: $repo (expected OWNER/REPO)" >&2; exit 2; }
case "$num" in ''|*[!0-9]*|0) echo "invalid issue number: $num" >&2; exit 2 ;; esac

command -v gh >/dev/null || { echo "gh is required" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

FAIL=""
# rest_get PATH -> prints body, returns non-zero after retries.
rest_get() {
  local path="$1" err out attempt
  err=$(mktemp)
  for attempt in 1 2 3; do
    if out=$(gh api "$path" 2>"$err"); then
      rm -f "$err"
      printf '%s' "$out"
      return 0
    fi
    if grep -qiE 'rate limit|secondary rate' "$err"; then
      cat "$err" >&2
      rm -f "$err"
      return 1
    fi
    [[ $attempt -lt 3 ]] && sleep 1
  done
  cat "$err" >&2
  rm -f "$err"
  return 1
}

# rest_paginated PATH -> prints a JSON array across all pages.
rest_paginated() {
  local path="$1" err out attempt
  err=$(mktemp)
  for attempt in 1 2 3; do
    if out=$(gh api --paginate "$path" --jq '.[]' 2>"$err"); then
      rm -f "$err"
      printf '%s' "$out" | jq -s '.' 2>/dev/null || return 1
      return 0
    fi
    if grep -qiE 'rate limit|secondary rate' "$err"; then
      cat "$err" >&2
      rm -f "$err"
      return 1
    fi
    [[ $attempt -lt 3 ]] && sleep 1
  done
  cat "$err" >&2
  rm -f "$err"
  return 1
}

unknown() {
  echo "VERDICT"
  echo "  UNKNOWN"
  echo "    - $1"
  exit 2
}

meta=$(rest_get "repos/$repo") || unknown "repos/$repo is unreachable (bad name, private, or API failure)"
canonical=$(printf '%s' "$meta" | jq -r '.full_name // empty' 2>/dev/null)
[[ -n "$canonical" && "$canonical" =~ $REPO_RE ]] || unknown "could not resolve canonical repo name"

issue=$(rest_get "repos/$canonical/issues/$num") || unknown "issue $canonical#$num is unreachable"
if printf '%s' "$issue" | jq -e '.pull_request != null' >/dev/null 2>&1; then
  echo "repo: $canonical"
  echo "issue: #$num"
  echo "VERDICT"
  echo "  BLOCKED"
  echo "    - #$num is a pull request, not an issue"
  exit 1
fi

comments=$(rest_paginated "repos/$canonical/issues/$num/comments?per_page=100") || \
  unknown "issue comments probe failed"
timeline=$(rest_paginated "repos/$canonical/issues/$num/timeline?per_page=100") || \
  unknown "issue timeline probe failed"

# A claim is a comment asserting the work is taken, not ordinary discussion of
# the bug. Match the first-person/imperative forms people actually use.
claim_re="(^|[^a-z0-9_])/claim([^a-z0-9_]|$)|\bclaim(ing|ed)? (this|it)\b|\bi('m| am) (working|taking)\b|\bi('ll| will) (take|work|fix|submit)\b|\bassign (me|this to me)\b|\bcan i (take|work)\b|\bwould like to (take|work|fix)\b"

title=$(printf '%s' "$issue" | jq -r '.title // ""' 2>/dev/null)
state=$(printf '%s' "$issue" | jq -r '.state // ""' 2>/dev/null)
assignees=$(printf '%s' "$issue" | jq -r '[.assignees[]?.login] | join(", ")' 2>/dev/null)
claims=$(printf '%s' "$comments" | jq -c --arg re "$claim_re" '
  [ .[]
    | . as $c
    | ($c.user.login // "") as $login
    | select(($c.user.type // "User") != "Bot")
    | select($login | test("\\[bot\\]$|(^|[-_])bot$|^app/|^dependabot$|^renovate$|^github-actions$|^copilot-swe-agent$"; "i") | not)
    | select(($c.body // "") | test($re; "i"))
    | {author: $login, url: ($c.html_url // ""), body: (($c.body // "") | gsub("[\\r\\n\\t]+"; " ") | .[0:160])} ]' 2>/dev/null) || \
  unknown "issue comments parse failed"
open_prs=$(printf '%s' "$timeline" | jq -c '
  [ .[]
    | select(.event == "cross-referenced")
    | .source.issue as $s
    | select($s != null and $s.pull_request != null and $s.state == "open")
    | {number: $s.number, title: ($s.title // ""), url: ($s.html_url // "")} ]
  | unique_by(.number)' 2>/dev/null) || \
  unknown "issue timeline parse failed"

echo "repo: $canonical"
echo "issue: #$num $title"
echo "state: $state"
echo "assignees: ${assignees:-none}"
claim_count=$(printf '%s' "$claims" | jq 'length')
pr_count=$(printf '%s' "$open_prs" | jq 'length')
echo "claim_comments: $claim_count"
if [[ "$claim_count" -gt 0 ]]; then
  printf '%s' "$claims" | jq -r '.[] | "  - [\(.author)] \(.body) \(.url)"'
fi
echo "open_linked_prs: $pr_count"
if [[ "$pr_count" -gt 0 ]]; then
  printf '%s' "$open_prs" | jq -r '.[] | "  - PR #\(.number) \(.title) \(.url)"'
fi

reasons=()
[[ "$state" != "open" ]] && reasons+=("issue is $state")
[[ -n "$assignees" ]] && reasons+=("issue is assigned to $assignees")
[[ "$claim_count" -gt 0 ]] && reasons+=("$claim_count claim comment(s)")
[[ "$pr_count" -gt 0 ]] && reasons+=("$pr_count open PR(s) reference the issue")

echo "VERDICT"
if [[ ${#reasons[@]} -gt 0 ]]; then
  echo "  BLOCKED"
  printf '    - %s\n' "${reasons[@]}"
  exit 1
fi
echo "  CLAIMABLE"
echo "    - open, unassigned, no claim comment, no open linked PR"
exit 0
