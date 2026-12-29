#!/usr/bin/env bash
# Shared helpers for oss-patch scripts. Sourced, not executed directly.

REPO_RE='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'

valid_repo() {
  [[ "$1" =~ $REPO_RE ]] || return 1
  case "$1" in
    .*|*/.*) return 1 ;;
  esac
  return 0
}

workspace_dir() {
  printf '%s/%s\n' "${OSS_PATCH_ROOT:-${TMPDIR:-/tmp}/oss-patch}" "${1//\//__}"
}

# Run `gh` with up to 3 attempts, passing stdout through (even when empty).
# Stderr is captured only to classify failures:
#   0 = success, 2 = HTTP 404, 1 = other failure after retries.
# No sleep after the last attempt.
gh_retry() {
  local err attempt rc
  for attempt in 1 2 3; do
    rc=0
    { err=$(gh "$@" 2>&1 1>&3); } 3>&1 || rc=$?
    if [[ $rc -eq 0 ]]; then
      return 0
    fi
    if [[ "$err" == *"HTTP 404"* ]]; then
      return 2
    fi
    if [[ $attempt -lt 3 ]]; then
      sleep 2
    fi
  done
  return 1
}
