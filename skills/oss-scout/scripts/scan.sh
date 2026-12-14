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
# Requires bash 3.2+ and gh. Avoids mapfile, `base64 -d` and `xargs -r` so it
# runs on macOS system bash.
set -uo pipefail

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'

repo=""
fast=0
for arg in "$@"; do
  case "$arg" in
    --fast) fast=1 ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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

# Portable base64 decode: GNU coreutils uses --decode, BSD/macOS uses -D.
b64decode() {
  if base64 --decode </dev/null >/dev/null 2>&1; then
    base64 --decode
  else
    base64 -D
  fi
}

# is_404_err FILE: true when gh's stderr says 404 specifically.
# Match gh's own prefix, not the URL, because repo names can contain "404".
is_404_err() {
  grep -qE '^gh: Not Found|HTTP 404' "$1" 2>/dev/null
}

# api PATH [jq-filter] -> stdout on success.
# Returns 0 ok, 1 not-found (a real answer), 2 probe failed (network, rate limit).
# A caller that conflates 1 and 2 will treat an unreadable probe as an absence.
api() {
  local path="$1" filter="${2:-}"
  local out err rc
  err=$(mktemp)
  if [[ -n "$filter" ]]; then
    out=$(gh api "$path" --jq "$filter" 2>"$err")
  else
    out=$(gh api "$path" 2>"$err")
  fi
  rc=$?
  if [[ $rc -ne 0 ]]; then
    if is_404_err "$err"; then
      rm -f "$err"
      return 1
    fi
    rm -f "$err"
    return 2
  fi
  rm -f "$err"
  printf '%s' "$out"
  return 0
}

# get_file: 0 body printed, 1 absent (404), 2 probe failed.
# The contents API returns content:"" with encoding:"none" for files over 1 MB.
# That is "could not read", not "does not exist", so it counts as a probe failure.
# Encoding and body are requested on separate lines to keep an empty body distinct.
get_file() {
  local out rc enc body
  out=$(api "repos/$repo/contents/$1" '(.encoding // "base64") + "\n" + .content')
  rc=$?
  [[ $rc -ne 0 ]] && return $rc
  enc=$(printf '%s\n' "$out" | head -1)
  body=$(printf '%s\n' "$out" | tail -n +2)
  # encoding "none" means the API refused to inline the body.
  [[ "$enc" == "none" ]] && return 2
  [[ -z "$body" ]] && return 1
  printf '%s' "$body" | b64decode 2>/dev/null
  return 0
}

# has_file: 0 present, 1 absent, 2 probe failed.
has_file() { get_file "$1" >/dev/null; }

# is_num: guard arithmetic on possibly-empty or non-numeric values.
is_num() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

hr() { printf '%s\n' "------------------------------------------------------------"; }

blockers=()
weak=()
unknowns=()

hr
echo "repo: $repo"

if ! meta=$(api "repos/$repo"); then
  echo "VERDICT"
  echo "  PROBE-FAILED"
  echo "    - repos/$repo is unreachable, private, or the API call failed"
  echo "    - not treating this as GOOD. check the repo name and \`gh auth status\`."
  exit 2
fi
echo "meta: $(printf '%s' "$meta" | jq -c '{stars:.stargazers_count,open_issues:.open_issues_count,pushed:.pushed_at,lang:.language,default_branch:.default_branch,archived:.archived}')"

archived=$(printf '%s' "$meta" | jq -r '.archived // false')
[[ "$archived" == "true" ]] && blockers+=("repo is archived")

# Workflow names, without mapfile.
# 404 means the repo genuinely has no workflows directory: a real answer.
# Any other failure means we cannot see the gates, so the verdict must be UNKNOWN.
# Names are kept newline-separated and iterated with `while read`, because a
# filename may contain spaces and word splitting would skip that file.
workflows=""
wf_probe=1
wf_json=$(api "repos/$repo/contents/.github/workflows" '.[].name')
wf_rc=$?
if [[ $wf_rc -eq 0 ]]; then
  workflows=$(printf '%s' "$wf_json" | grep -E '\.ya?ml$' || true)
elif [[ $wf_rc -ne 1 ]]; then
  wf_probe=0
fi

hr
echo "GATES"

has_file VOUCHED.td
case $? in
  0) blockers+=("VOUCHED.td present (vouch-gated repo)"); echo "  VOUCHED.td: PRESENT" ;;
  1) echo "  VOUCHED.td: absent" ;;
  *) unknowns+=("VOUCHED.td probe failed"); echo "  VOUCHED.td: UNKNOWN (probe failed)" ;;
esac

if [[ $wf_probe -eq 0 ]]; then
  unknowns+=(".github/workflows probe failed")
  echo "  vouch/spam workflow: UNKNOWN (workflows unreadable)"
else
  wf_hits=""
  while IFS= read -r wf; do
    [[ -z "$wf" ]] && continue
    if printf '%s' "$wf" | grep -qiE 'vouch|slop|spam'; then
      wf_hits="$wf_hits $wf"
      continue
    fi
    body=$(get_file ".github/workflows/$wf")
    body_rc=$?
    if [[ $body_rc -eq 2 ]]; then
      unknowns+=(".github/workflows/$wf body probe failed")
    elif [[ $body_rc -eq 0 ]] && printf '%s' "$body" | grep -qiE 'unvouched|vouch-check|close.*(spam|slop)'; then
      wf_hits="$wf_hits $wf"
    fi
  done <<< "$workflows"
  if [[ -n "${wf_hits// /}" ]]; then
    blockers+=("vouch/spam gating workflow:$wf_hits")
    echo "  vouch/spam workflow:$wf_hits"
  else
    echo "  vouch/spam workflow: none found"
  fi
fi

if [[ $wf_probe -eq 0 ]]; then
  unknowns+=("CI probe failed")
  echo "  tests-in-ci: UNKNOWN"
else
  ci="no"
  while IFS= read -r wf; do
    [[ -z "$wf" ]] && continue
    body=$(get_file ".github/workflows/$wf")
    body_rc=$?
    if [[ $body_rc -eq 2 ]]; then
      unknowns+=(".github/workflows/$wf body probe failed")
      continue
    fi
    if [[ $body_rc -eq 0 ]] && printf '%s' "$body" | grep -qiE 'pytest|npm (run )?test|bun test|go test|cargo test|cargo nextest|vitest|jest|make test|tox|nox|zig build test|mix test|rspec|dotnet test|mvn .*test|gradle.*test'; then
      ci="yes ($wf)"
      break
    fi
  done <<< "$workflows"
  echo "  tests-in-ci: $ci"
  [[ "$ci" == "no" && ${#unknowns[@]} -eq 0 ]] && weak+=("no CI workflow running tests")
fi

hr
echo "RUBRIC"

rubric_present=0
for f in AGENTS.md CLAUDE.md CONTRIBUTING.md .github/copilot-instructions.md \
         .coderabbit.yaml .greptile/config.json .greptile/rules.md greptile.json \
         .github/PULL_REQUEST_TEMPLATE.md; do
  has_file "$f"
  case $? in
    0) printf '  %-40s PRESENT\n' "$f"; rubric_present=$((rubric_present+1)) ;;
    2) unknowns+=("$f probe failed") ;;
  esac
done
[[ $rubric_present -eq 0 ]] && weak+=("no readable rubric file (AGENTS.md / CONTRIBUTING.md / template)")

ban=""
ban_probe_failed=0
for f in CONTRIBUTING.md AGENTS.md .github/copilot-instructions.md; do
  body=$(get_file "$f")
  rc=$?
  # A failed probe cannot rule out a ban, so it must not read as "no ban".
  if [[ $rc -eq 2 ]]; then
    ban_probe_failed=1
    unknowns+=("$f probe failed (AI policy unreadable)")
    continue
  fi
  [[ $rc -ne 0 ]] && continue
  if printf '%s' "$body" | grep -qiE 'no (ai|llm|machine)[- ]generated|do not (use|submit) (ai|llm)|ai contributions? (are|is) (not|prohibited|banned)'; then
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
  body=$(get_file "$f")
  rc=$?
  [[ $rc -eq 2 ]] && unknowns+=("$f probe failed (disclosure unknown)")
  [[ $rc -ne 0 ]] && continue
  if printf '%s' "$body" | grep -qiE 'agent disclosure|ai disclosure|disclose.*(ai|agent)'; then
    echo "  disclosure: REQUIRED (see $f)"; break
  fi
done

hr
echo "SIGNALS"

merged=$(api "search/issues?q=repo:$repo+type:pr+is:merged&per_page=1" '.total_count')
if [[ $? -eq 0 ]] && is_num "$merged"; then
  echo "  merged PRs (all authors): $merged"
else
  unknowns+=("merged PR count probe failed")
  echo "  merged PRs (all authors): UNKNOWN"
fi

open_prs=$(api "repos/$repo/pulls?state=open&per_page=100" 'length')
if [[ $? -eq 0 ]] && is_num "$open_prs"; then
  echo "  open PRs: $open_prs"
  [[ "$open_prs" -ge 50 ]] && weak+=("open PRs >= 50 (queue saturated)")
else
  unknowns+=("open PR count probe failed")
  echo "  open PRs: UNKNOWN"
fi

recent=$(api "repos/$repo/pulls?state=closed&per_page=20&sort=updated&direction=desc")
recent_rc=$?
if [[ $recent_rc -eq 0 ]]; then
  # Upper median of hours from open to merge. For an even count this takes the
  # higher of the two middle values rather than averaging them.
  lat=$(printf '%s' "$recent" | jq -r '
    [ .[] | select(.merged_at != null)
      | (((.merged_at|fromdate) - (.created_at|fromdate)) / 3600) ]
    | if length > 0 then (sort | .[length/2|floor] | floor) else empty end' 2>/dev/null)
  if is_num "$lat"; then
    echo "  median merge hours (recent 20): $lat"
    [[ "$lat" -gt 168 ]] && weak+=("slow merge queue (${lat}h)")
  else
    echo "  median merge hours (recent 20): no merged PRs in window"
    weak+=("no merged PRs in the recent window")
  fi

  # Closed shop detection: all recent merges from one account.
  authors=$(printf '%s' "$recent" | jq -r '[.[] | select(.merged_at != null) | .user.login] | unique | length' 2>/dev/null)
  if is_num "$authors"; then
    echo "  distinct authors among recent merges: $authors"
    [[ "$authors" -le 1 ]] && weak+=("only one author among recent merges (closed shop)")
  fi

  # Reviewer identities cost two API calls per PR. That is the slowest part of
  # scan, so --fast skips it rather than the trailing digest.
  if [[ $fast -eq 0 ]]; then
    bots=$(printf '%s' "$recent" | jq -r '.[].number' 2>/dev/null | head -5 | while read -r n; do
        [[ -z "$n" ]] && continue
        gh api "repos/$repo/pulls/$n/reviews" --jq '.[].user.login' 2>/dev/null
        gh api "repos/$repo/pulls/$n/comments" --jq '.[].user.login' 2>/dev/null
      done | sort | uniq -c | sort -rn | head -5)
    echo "  recent reviewers:"
    printf '%s\n' "${bots:-    (none found)}" | sed 's/^/    /'
  else
    echo "  recent reviewers: (skipped by --fast)"
  fi
else
  unknowns+=("recent PR probe failed")
  echo "  median merge hours (recent 20): UNKNOWN"
  recent="[]"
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
echo "  Next: pick a bug class (references/bug-classes.md), then hunt instances."

[[ $fast -eq 1 ]] && exit 0

hr
echo "BOT RUBRIC DIGEST (best effort, last 8 PRs)"
printf '%s' "$recent" | jq -r '.[].number' 2>/dev/null | head -8 | while read -r n; do
    [[ -z "$n" ]] && continue
    gh api "repos/$repo/pulls/$n/comments" \
      --jq '.[] | select(.user.login|test("coderabbit|greptile|codex|bot")) | .body' 2>/dev/null
  done | sed 's/<[^>]*>//g' | grep -oE '[A-Z][^.]{25,110}\.' |
  sort | uniq -c | sort -rn | head -12 | sed 's/^/    /'
echo "    (empty means no bot reviews in the recent window)"
