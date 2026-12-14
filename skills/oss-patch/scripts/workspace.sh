#!/usr/bin/env bash
# Clone a repo into an isolated scratch workspace. Never touches the user's tree.
#
# Usage: workspace.sh [--fresh] OWNER/REPO
#   --fresh discards an existing workspace and clones again.
#
# The workspace path is derived from the repo name but validated and confined to
# a per-repo directory under $OSS_PATCH_ROOT, so a crafted name cannot escape it.
#
# Exit codes: 0 ok, 1 clone failed, 2 usage.
set -euo pipefail

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'
# Reject path traversal components even though dots are legal in repo names.
unsafe_repo() {
  case "$1" in
    .*|*/.*) return 0 ;;
  esac
  return 1
}

fresh=0
repo=""
for arg in "$@"; do
  case "$arg" in
    --fresh) fresh=1 ;;
    -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $arg" >&2; exit 2 ;;
    *)
      if [[ -n "$repo" ]]; then echo "unexpected argument: $arg" >&2; exit 2; fi
      repo="$arg"
      ;;
  esac
done

if [[ -z "$repo" ]]; then
  echo "usage: workspace.sh [--fresh] OWNER/REPO" >&2
  exit 2
fi
if ! [[ "$repo" =~ $REPO_RE ]]; then
  echo "invalid repo: $repo (expected OWNER/REPO, no path components)" >&2
  exit 2
fi
if unsafe_repo "$repo"; then
  echo "invalid repo: $repo (path traversal is not a repo name)" >&2
  exit 2
fi

# Root must be a directory we created. Default under TMPDIR.
root="${OSS_PATCH_ROOT:-${TMPDIR:-/tmp}/oss-patch}"
mkdir -p "$root"
# Refuse a symlinked root: an attacker could point it anywhere.
if [[ -L "$root" ]]; then
  echo "refusing: $root is a symlink" >&2
  exit 2
fi
root=$(cd "$root" && pwd -P)

slug="${repo//\//__}"
# Defence in depth: the validated repo cannot contain '/', but assert the slug
# stays a plain name before it is used in a path or an rm.
if ! [[ "$slug" =~ ^[A-Za-z0-9_.-]+$ ]]; then
  echo "refusing: unsafe workspace name '$slug'" >&2
  exit 2
fi
dir="$root/$slug"

if [[ $fresh -eq 1 && -d "$dir" ]]; then
  # Only remove a directory we own and that sits directly under root.
  if [[ "$(cd "$dir" && pwd -P)" == "$root/$slug" ]]; then
    rm -rf -- "$dir"
  else
    echo "refusing: $dir does not resolve under $root" >&2
    exit 2
  fi
fi

if [[ -d "$dir/.git" ]]; then
  echo "reusing $dir"
  # Network hiccups must not fail the run; the existing checkout is still usable.
  git -C "$dir" fetch --all --prune --quiet 2>/dev/null || echo "  warning: fetch failed, using the existing checkout"
  base=$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##' || echo main)
  git -C "$dir" checkout --quiet "$base" 2>/dev/null || true
  git -C "$dir" pull --ff-only --quiet 2>/dev/null || true
else
  if ! git clone --quiet --filter=blob:none "https://github.com/$repo.git" "$dir"; then
    echo "clone failed: $repo" >&2
    exit 1
  fi
fi

echo "workspace: $dir"
git -C "$dir" log -1 --format='head: %h %s (%cr)'
cat <<'NOTE'

Before running anything in here:
  unset GH_TOKEN GITHUB_TOKEN   # repo build/test scripts must not see your token
Run the repo's own tests first, offline where possible.
NOTE
