#!/usr/bin/env bash
# Push a fix branch to the user's fork and open a PR against upstream.
#
# Usage:
#   submit.sh --repo OWNER/REPO --branch NAME --title TITLE --body-file PATH [--confirm]
#
# Without --confirm it prints exactly what it would run and exits 0. With
# --confirm it forks if needed, pushes to the fork, and opens the PR.
#
# It never pushes to the upstream repo. The branch lives on the user's fork, and
# the PR is opened with --head <you>:<branch>.
#
# Exit codes: 0 ok, 1 failure, 2 usage.
set -uo pipefail

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'

repo=""; branch=""; title=""; body_file=""; confirm=0
# need_value guards against `--flag` with no following argument: `shift 2` with
# one positional left is a no-op, which would spin this loop forever.
need_value() {
  if [[ $# -lt 2 ]]; then
    echo "missing value for $1" >&2
    exit 2
  fi
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) need_value "$@"; repo="$2"; shift 2 ;;
    --branch) need_value "$@"; branch="$2"; shift 2 ;;
    --title) need_value "$@"; title="$2"; shift 2 ;;
    --body-file) need_value "$@"; body_file="$2"; shift 2 ;;
    --confirm) confirm=1; shift ;;
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

for v in repo branch title body_file; do
  if [[ -z "${!v}" ]]; then
    echo "missing --${v//_/-}" >&2
    exit 2
  fi
done

if ! [[ "$repo" =~ $REPO_RE ]]; then
  echo "invalid repo: $repo" >&2
  exit 2
fi
case "$branch" in
  # Slashes are normal in branch names; reject the shapes that break refs or
  # escape the workspace.
  *..*|*/|/*|.*|-*|*' '*|*'~'*|*'^'*|*':'*|*'?'*|*'*'*|*'['*|*'\\'*)
    echo "invalid branch name: $branch" >&2; exit 2 ;;
esac
[[ -f "$body_file" ]] || { echo "no such body file: $body_file" >&2; exit 2; }
command -v gh >/dev/null || { echo "gh is required" >&2; exit 2; }

root="${OSS_PATCH_ROOT:-${TMPDIR:-/tmp}/oss-patch}"
dir="$root/${repo//\//__}"
[[ -d "$dir/.git" ]] || { echo "workspace missing: $dir (run workspace.sh $repo)" >&2; exit 1; }

# gh api with retries: the API drops connections intermittently, and a single
# EOF must not be read as "not authenticated".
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

me=$(gh_retry api user --jq '.login')
[[ -n "$me" ]] || { echo "cannot determine the authenticated user after 3 tries (gh auth status)" >&2; exit 1; }

upstream_owner="${repo%%/*}"
upstream_name="${repo##*/}"

# Refuse the obvious mistake: pushing to a repo you own is not upstream work.
if [[ "$me" == "$upstream_owner" ]]; then
  echo "refusing: $repo is owned by you ($me). this pipeline is for upstream repos." >&2
  exit 1
fi

plan() { printf '  %s\n' "$*"; }

echo "plan:"
plan "fork:   $repo -> $me/$upstream_name"
plan "remote: fork -> https://github.com/$me/$upstream_name.git"
plan "branch: $branch (created from the workspace HEAD)"
plan "push:   git push fork $branch"
plan "pr:     gh pr create --repo $repo --base <default> --head $me:$branch"
echo

if [[ $confirm -eq 0 ]]; then
  echo "dry run. re-run with --confirm to execute."
  exit 0
fi

# 1. Fork if the user does not already have one.
# A repo at me/NAME is not necessarily a fork of the upstream. If it exists but
# is not a fork of $repo, pushing there would put the branch in the wrong place.
# A failed lookup is not "no fork": creating one on a network error would be a
# wrong action taken from an unreadable probe.
fork_json=$(gh_retry api "repos/$me/$upstream_name")
fork_rc=$?
if [[ $fork_rc -eq 0 ]]; then
  is_fork=$(printf '%s' "$fork_json" | jq -r '.fork // false')
  parent=$(printf '%s' "$fork_json" | jq -r '.parent.full_name // ""')
  if [[ "$is_fork" != "true" || "$parent" != "$repo" ]]; then
    echo "refusing: $me/$upstream_name exists but is not a fork of $repo" >&2
    echo "  (fork=$is_fork parent=${parent:-none})" >&2
    exit 1
  fi
  echo "fork exists: $me/$upstream_name"
  # A stale fork branches from an old base and drags unrelated commits into the
  # PR. Compare the fork's parent tip against the workspace base.
  upstream_branch=$(gh_retry api "repos/$repo" --jq '.default_branch')
  upstream_tip=""
  if [[ -n "$upstream_branch" ]]; then
    upstream_tip=$(gh_retry api "repos/$repo/commits/$upstream_branch" --jq '.sha')
  fi
  fork_base=$(git -C "$dir" rev-parse HEAD 2>/dev/null)
  if [[ -n "$upstream_tip" && -n "$fork_base" ]] && \
     ! git -C "$dir" cat-file -e "$upstream_tip^{commit}" 2>/dev/null; then
    echo "warning: the workspace has not fetched upstream tip $upstream_tip" >&2
    echo "  run: git -C $dir fetch origin" >&2
  fi
elif [[ $fork_rc -ne 0 ]]; then
  # gh_retry only returns 0 or 1, and 1 covers both "no fork yet" and a network
  # failure. Distinguish by checking whether the API is reachable at all: a
  # failed lookup must not silently become a fork-creation.
  if ! gh_retry api "repos/$me" --jq '.login' >/dev/null; then
    echo "refusing: cannot reach the GitHub API to check for an existing fork" >&2
    echo "  fix the network or \`gh auth status\` and re-run" >&2
    exit 1
  fi
  echo "creating fork ..."
  if ! gh repo fork "$repo" --clone=false 2>&1 | tail -2; then
    echo "fork failed" >&2
    exit 1
  fi
  # The fork may take a moment to appear.
  for _ in 1 2 3 4 5 6; do
    gh api "repos/$me/$upstream_name" >/dev/null 2>&1 && break
    sleep 2
  done
fi

# 2. Point a remote at the fork.
if git -C "$dir" remote get-url fork >/dev/null 2>&1; then
  git -C "$dir" remote set-url fork "https://github.com/$me/$upstream_name.git"
else
  git -C "$dir" remote add fork "https://github.com/$me/$upstream_name.git"
fi

# 3. Create the branch from the current HEAD.
base=$(gh_retry api "repos/$repo" --jq '.default_branch')
[[ -n "$base" ]] || { echo "cannot read the default branch of $repo" >&2; exit 1; }

if git -C "$dir" rev-parse --verify "$branch" >/dev/null 2>&1; then
  echo "branch exists: $branch"
  # An old branch may be based on a stale upstream commit, which drags unrelated
  # changes into the PR.
  if ! git -C "$dir" merge-base --is-ancestor "origin/$base" "$branch" 2>/dev/null; then
    echo "refusing: $branch is not based on origin/$base" >&2
    echo "  rebase it onto origin/$base, or pick a new branch name" >&2
    exit 1
  fi
  git -C "$dir" checkout --quiet "$branch"
else
  git -C "$dir" checkout --quiet -b "$branch"
fi

# 4. Refuse to open an empty PR: the branch must contain commits the base lacks.
if git -C "$dir" rev-parse --verify "origin/$base" >/dev/null 2>&1; then
  ahead=$(git -C "$dir" rev-list --count "origin/$base..$branch" 2>/dev/null || echo 0)
  if [[ "${ahead:-0}" -eq 0 ]]; then
    echo "refusing: $branch has no commits ahead of origin/$base (empty PR)" >&2
    exit 1
  fi
  echo "commits ahead of origin/$base: $ahead"
fi

if [[ -n "$(git -C "$dir" status --porcelain)" ]]; then
  echo "warning: uncommitted changes in the workspace are not included in the push" >&2
fi

# 5. Push to the fork only.
if ! git -C "$dir" push --set-upstream fork "$branch"; then
  echo "push to fork failed" >&2
  exit 1
fi

# 6. Open the PR with an explicit head, so it never targets a branch we do not own.
if ! gh pr create --repo "$repo" --base "$base" --head "$me:$branch" \
     --title "$title" --body-file "$body_file"; then
  echo "pr creation failed" >&2
  exit 1
fi

