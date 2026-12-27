#!/usr/bin/env bash
# Remove the scratch workspace and, optionally, the user's fork left by a session.
#
# Usage: teardown.sh [--fork] [--force] [--dry-run] OWNER/REPO
#
#   --fork      also delete the fork $me/NAME (only if it is a fork of REPO and
#               has no open PRs from $me, unless --force).
#   --force     delete the fork even when open PRs from $me are listed.
#   --dry-run   print what would be removed, remove nothing.
#
# The ledger (~/.local/state/oss-skills/patch/ledger.json) is state, not junk:
# it is never touched. Sandbox runs leave nothing on the host to clean.
#
# Exit codes: 0 ok, 1 failure, 2 usage.
set -uo pipefail

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'

do_fork=0
force=0
dry_run=0
repo=""
for arg in "$@"; do
  case "$arg" in
    --fork) do_fork=1 ;;
    --force) force=1 ;;
    --dry-run) dry_run=1 ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *)
      if [[ -n "$repo" ]]; then echo "unexpected argument: $arg" >&2; exit 2; fi
      repo="$arg"
      ;;
  esac
done

if [[ -z "$repo" ]]; then
  echo "usage: teardown.sh [--fork] [--force] [--dry-run] OWNER/REPO" >&2
  exit 2
fi
if ! [[ "$repo" =~ $REPO_RE ]]; then
  echo "invalid repo: $repo (expected OWNER/REPO, no path components)" >&2
  exit 2
fi
case "$repo" in
  .*|*/.*) echo "invalid repo: $repo" >&2; exit 2 ;;
esac

root="${OSS_PATCH_ROOT:-${TMPDIR:-/tmp}/oss-patch}"
slug="${repo//\//__}"
[[ "$slug" =~ ^[A-Za-z0-9_.-]+$ ]] || { echo "refusing: unsafe slug '$slug'" >&2; exit 2; }
dir="$root/$slug"

# 1. Workspace: only remove a directory we own directly under root.
if [[ -d "$dir" ]]; then
  if [[ "$(cd "$dir" && pwd -P)" != "$root/$slug" ]]; then
    echo "refusing: $dir does not resolve under $root" >&2
    exit 1
  fi
  if [[ $dry_run -eq 1 ]]; then
    echo "would remove workspace: $dir"
  else
    rm -rf -- "$dir"
    echo "removed workspace: $dir"
  fi
else
  echo "no workspace at $dir"
fi

if [[ $do_fork -eq 0 ]]; then
  echo "fork left in place (re-run with --fork to delete it)"
  exit 0
fi

# 2. Fork: verify it is a fork of this repo, and check open PRs from it.
command -v gh >/dev/null || { echo "gh is required for --fork" >&2; exit 1; }

gh_retry() {
  local out rc attempt
  for attempt in 1 2 3; do
    out=$(gh "$@" 2>/dev/null)
    rc=$?
    if [[ $rc -eq 0 && -n "$out" ]]; then
      printf '%s' "$out"
      return 0
    fi
    sleep 2
  done
  return 1
}

me=$(gh_retry api user --jq '.login') || { echo "cannot determine the authenticated user" >&2; exit 1; }
upstream_owner="${repo%%/*}"
upstream_name="${repo##*/}"

if [[ "$me" == "$upstream_owner" ]]; then
  echo "not touching $repo: owned by you, not a fork target"
  exit 0
fi

fork_json=$(gh_retry api "repos/$me/$upstream_name")
fork_rc=$?
if [[ $fork_rc -ne 0 ]]; then
  # Distinguish "no such fork" from a network/auth failure: a failed probe
  # must not be reported as a clean teardown.
  if ! gh_retry api "repos/$me" --jq '.login' >/dev/null; then
    echo "cannot reach the GitHub API to check the fork; nothing deleted" >&2
    exit 1
  fi
  echo "no fork at $me/$upstream_name"
  exit 0
fi
is_fork=$(printf '%s' "$fork_json" | jq -r '.fork // false')
parent=$(printf '%s' "$fork_json" | jq -r '.parent.full_name // ""')
if [[ "$is_fork" != "true" || "$parent" != "$repo" ]]; then
  echo "refusing: $me/$upstream_name exists but is not a fork of $repo" >&2
  echo "  (fork=$is_fork parent=${parent:-none})" >&2
  exit 1
fi

if [[ $force -eq 0 ]]; then
  prs=$(gh_retry api "repos/$repo/pulls?state=open&per_page=100" \
        --jq "[.[] | select(.head.repo.owner.login == \"$me\" and .head.repo.name == \"$upstream_name\")] | .[] | \"#\\(.number) \\(.html_url)\"")
  pr_rc=$?
  if [[ $pr_rc -ne 0 ]]; then
    echo "cannot check open PRs from $me/$upstream_name; not deleting the fork" >&2
    echo "  re-run with --force to delete anyway" >&2
    exit 1
  fi
  if [[ -n "$prs" ]]; then
    echo "refusing: open PRs use this fork:" >&2
    printf '  %s\n' "$prs" >&2
    echo "  re-run with --force to delete anyway" >&2
    exit 1
  fi
fi

if [[ $dry_run -eq 1 ]]; then
  echo "would delete fork: $me/$upstream_name"
  exit 0
fi
if ! gh repo delete "$me/$upstream_name" --yes 2>&1 | tail -2; then
  echo "fork deletion failed (needs the delete_repo scope: gh auth refresh -s delete_repo)" >&2
  exit 1
fi
echo "deleted fork: $me/$upstream_name"
