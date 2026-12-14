#!/usr/bin/env bash
# Score a candidate list on four axes.
#
# Usage: targets.sh FILE
#        targets.sh < FILE
#
# Reads `owner/repo` per line. Blank lines and `#` comments are ignored.
# Exit codes: 0 ok, 2 usage or unreadable input.
set -uo pipefail

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'

src="${1:-}"
if [[ -n "$src" ]]; then
  [[ -f "$src" ]] || { echo "no such file: $src" >&2; exit 2; }
  [[ -r "$src" ]] || { echo "cannot read: $src" >&2; exit 2; }
  exec 3<"$src"
else
  # Refuse to block forever when invoked interactively with no input.
  if [[ -t 0 ]]; then
    echo "usage: targets.sh FILE   (or pipe a list of owner/repo lines)" >&2
    exit 2
  fi
  exec 3<&0
fi

command -v gh >/dev/null || { echo "gh is required" >&2; exit 2; }
command -v jq >/dev/null || { echo "jq is required" >&2; exit 2; }

printf '%-38s %6s %5s %8s %6s %s\n' REPO STARS DOMAIN VIS RESP ACCESS
printf '%s\n' "-------------------------------------------------------------------------------"

rows=0
while IFS= read -r repo <&3 || [[ -n "$repo" ]]; do
  # Strip CR so CRLF files work, then trim.
  repo="${repo%$'\r'}"
  repo="${repo#"${repo%%[![:space:]]*}"}"
  repo="${repo%"${repo##*[![:space:]]}"}"
  [[ -z "$repo" || "$repo" == \#* ]] && continue

  repo="${repo#https://github.com/}"
  repo="${repo%.git}"
  repo="${repo%/}"

  if ! [[ "$repo" =~ $REPO_RE ]]; then
    printf '%-38s %s\n' "${repo:0:38}" "invalid (expected OWNER/REPO)"
    continue
  fi
  rows=$((rows+1))

  meta=$(gh api "repos/$repo" --jq '[.stargazers_count, (.topics // [] | join(",")), (.description // ""), .archived] | @tsv' 2>/dev/null)
  if [[ -z "$meta" ]]; then
    printf '%-38s %s\n' "$repo" "unreachable"
    continue
  fi
  IFS=$'\t' read -r stars topics desc archived <<<"$meta"
  if [[ "$archived" == "true" ]]; then
    printf '%-38s %6s  archived\n' "$repo" "$stars"
    continue
  fi

  # Domain fit: topics or description match AI/agent/LLM vocabulary.
  if printf '%s %s' "$topics" "$desc" | grep -qiE 'agent|llm|ai-|genai|mcp|rag|eval|prompt|inference|transformer|embedding|vector'; then
    domain="yes"
  else
    domain="no"
  fi

  # Visibility: contributor count decides whether a name is listable.
  # The contributors endpoint caps at 100 per page, so read the Link header's
  # rel="last" page number instead of assuming one page is the total.
  # sed is used rather than gawk's match() array form so macOS awk works too.
  last_page=$(gh api "repos/$repo/contributors?per_page=1&anon=0" --include 2>/dev/null |
    tr -d '\r' |
    grep -i '^link:' |
    sed -n 's/.*[?&]page=\([0-9][0-9]*\)>; rel="last".*/\1/p' |
    head -1)
  if [[ -n "$last_page" ]]; then
    total="$last_page"
  else
    # No Link header means a single page: count what came back.
    total=$(gh api "repos/$repo/contributors?per_page=100&anon=0" --jq 'length' 2>/dev/null)
  fi
  if [[ -z "$total" ]] || ! [[ "$total" =~ ^[0-9]+$ ]]; then
    vis="?"
  elif [[ "$total" -gt 300 ]]; then
    vis="dilute"
  elif [[ "$total" -ge 3 ]]; then
    vis="ok"
  else
    vis="tiny"
  fi

  # Responsiveness: median hours open->merge on the last 20 merged PRs.
  # floor() because jq's .[i] on a sorted float array yields a float, and bash
  # arithmetic rejects decimals.
  resp_raw=$(gh api "repos/$repo/pulls?state=closed&per_page=20&sort=updated&direction=desc" \
    --jq '[.[] | select(.merged_at != null) | (((.merged_at|fromdate) - (.created_at|fromdate)) / 3600)] | if length > 0 then (sort | .[length/2|floor] | floor) else empty end' 2>/dev/null)
  if [[ $? -ne 0 ]]; then
    resp="?"          # probe failed; distinct from "no merged PRs"
  elif [[ -z "${resp_raw:-}" ]] || ! [[ "$resp_raw" =~ ^[0-9]+$ ]]; then
    resp="none"
  elif [[ "$resp_raw" -le 24 ]]; then
    resp="${resp_raw}h"
  else
    resp="$((resp_raw / 24))d"
  fi

  # Access: cheap gate probe. scan.sh is the definitive check.
  # A failed probe must not read as "open": that is the same mistake as
  # treating an unreadable gate as an absent one.
  access="open"
  if gh api "repos/$repo/contents/VOUCHED.td" --jq '.name' >/dev/null 2>&1; then
    access="VOUCHED"
  else
    wf_json=$(gh api "repos/$repo/contents/.github/workflows" --jq '.[].name' 2>/dev/null)
    if [[ $? -ne 0 ]]; then
      access="?"
    else
      hit=$(printf '%s\n' "$wf_json" | grep -ci 'vouch' || true)
      [[ "${hit:-0}" -gt 0 ]] && access="vouch-wf"
    fi
  fi

  printf '%-38s %6s %5s %8s %6s %s\n' "$repo" "$stars" "$domain" "$vis" "$resp" "$access"
done

printf '%s\n' "-------------------------------------------------------------------------------"
echo "DOMAIN: yes = topics/description match AI vocabulary."
echo "VIS:    ok = 3-300 contributors (listable); dilute = >300; tiny = <3."
echo "RESP:   median hours open->merge over last 20 merged."
echo "ACCESS: run ../oss-scout/scripts/scan.sh OWNER/REPO --fast for the definitive gate check."

[[ $rows -eq 0 ]] && { echo "no candidates read" >&2; exit 2; }
exit 0
