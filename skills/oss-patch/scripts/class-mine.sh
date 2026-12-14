#!/usr/bin/env bash
# Find sibling instances of a bug class in a repo workspace.
#
# Usage:
#   class-mine.sh --repo OWNER/REPO --class NAME
#   class-mine.sh --repo OWNER/REPO --from-pr N [--class NAME]
#
# --from-pr prints a merged fix and suggests which class it belongs to. Pass the
# class back in to mine siblings, or let the script infer it from the patch.
#
# Exit codes: 0 ok, 1 workspace missing or rg failed, 2 usage.
set -uo pipefail

repo=""; klass=""; from_pr=""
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
    --class) need_value "$@"; klass="$2"; shift 2 ;;
    --from-pr) need_value "$@"; from_pr="$2"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$repo" ]]; then
  echo "usage: class-mine.sh --repo OWNER/REPO (--class NAME | --from-pr N)" >&2
  exit 2
fi
if [[ -z "$klass" && -z "$from_pr" ]]; then
  echo "need --class or --from-pr" >&2
  exit 2
fi
if ! [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  echo "invalid repo: $repo" >&2
  exit 2
fi

command -v gh >/dev/null || { echo "gh is required" >&2; exit 2; }
command -v rg >/dev/null || { echo "ripgrep (rg) is required" >&2; exit 2; }

root="${OSS_PATCH_ROOT:-${TMPDIR:-/tmp}/oss-patch}"
dir="$root/${repo//\//__}"
if [[ ! -d "$dir/.git" ]]; then
  echo "workspace missing: $dir" >&2
  echo "run: workspace.sh $repo" >&2
  exit 1
fi

# Infer the class from a merged PR's patch when not given.
if [[ -n "$from_pr" ]]; then
  echo "=== reference fix: $repo#$from_pr ==="
  if ! info=$(gh api "repos/$repo/pulls/$from_pr" 2>&1); then
    echo "failed to read $repo#$from_pr" >&2
    echo "$info" >&2
    exit 1
  fi
  printf '%s' "$info" | jq -r '"\(.title)\n+\(.additions)/-\(.deletions) across \(.changed_files) files\n"'
  patch=$(gh api "repos/$repo/pulls/$from_pr/files" --jq '.[] | "--- \(.filename)\n\(.patch // "")"' 2>/dev/null) || {
    echo "failed to read the patch" >&2
    exit 1
  }
  printf '%s\n' "$patch" | head -80
  echo
  echo "=== files it touched ==="
  gh api "repos/$repo/pulls/$from_pr/files" --jq '.[].filename' 2>/dev/null

  if [[ -z "$klass" ]]; then
    # Infer from the patch text. First match wins; the mapping mirrors the
    # class definitions in references/bug-classes.md.
    inferred=""
    if printf '%s' "$patch" | grep -qE '^\+.*\b(400|BadRequest|INVALID_ARGUMENT)'; then
      inferred="http-status"
    elif printf '%s' "$patch" | grep -qiE '^\+.*\\r|crlf|line_end|splitlines'; then
      inferred="crlf"
    elif printf '%s' "$patch" | grep -qiE '^\+.*(bom|feff|\\ufeff)'; then
      inferred="bom"
    elif printf '%s' "$patch" | grep -qiE '^\+.*(surrogate|0xd800|0xdc00|codePoint|isHighSurrogate)'; then
      inferred="surrogate"
    elif printf '%s' "$patch" | grep -qiE '^\+.*(escapeRegExp|RegExp|LIKE|literal|glob)'; then
      inferred="literal-char"
    elif printf '%s' "$patch" | grep -qiE '^\+.*(is_empty|is_none|null check|\.length ==|len\(\))'; then
      inferred="input-validation"
    elif printf '%s' "$patch" | grep -qiE '^\+.*(version|semver|compare.*part)'; then
      inferred="version-compare"
    elif printf '%s' "$patch" | grep -qiE '^\+.*(cursor|offset|limit|pagination)'; then
      inferred="pagination"
    fi

    if [[ -z "$inferred" ]]; then
      echo
      echo "could not infer a class from this patch. Re-run with --class."
      echo "known: http-status crlf bom surrogate literal-char input-validation version-compare pagination resource-release"
      exit 1
    fi
    echo
    echo "inferred class: $inferred  (override with --class)"
    klass="$inferred"
  fi
fi

cd "$dir" || { echo "cannot enter $dir" >&2; exit 1; }

case "$klass" in
  http-status)
    pat='500|InternalServerError|INTERNAL_ERROR|internal_error|status_code=5|status: 5'
    hint='client-caused failures returning 5xx' ;;
  crlf)
    pat='split\(.\\n.\)|split\(.\\\\n.\)|\\r\\n|trim\(\)|trimEnd'
    hint='LF-only parsing of possibly-CRLF input' ;;
  bom)
    pat='JSON\.parse|readFile|read_text|parse.*frontmatter|yaml\.|toml\.'
    hint='file readers with no BOM handling' ;;
  surrogate)
    pat='slice\(|substring\(|substr\(|truncate|\[\.\.\.|\.\.\.\)'
    hint='string truncation that can split a code point' ;;
  literal-char)
    pat='new RegExp|replace\(/|LIKE |glob|escape|\.split\(.[./#%]'
    hint='literal chars treated as syntax' ;;
  input-validation)
    pat='\.length\s*[-+*]|\[0\]|new Array\(|Math\.max|parseInt|Number\('
    hint='degenerate input reaching a computation' ;;
  version-compare)
    pat='split\(.\.\).*\[0\]|compareVersion|version.*[<>]=?|minimum'
    hint='string or major-only version comparison' ;;
  pagination)
    pat='cursor|offset|limit|ORDER BY|orderBy|sortBy|nextPage'
    hint='tie in sort key breaks paging' ;;
  resource-release)
    pat='finally|defer |close\(|release|unlock|clearTimeout|AbortSignal|Drop for'
    hint='resource not released on cancel or error' ;;
  *)
    echo "unknown class: $klass" >&2
    echo "known: http-status crlf bom surrogate literal-char input-validation version-compare pagination resource-release" >&2
    exit 2 ;;
esac

echo
echo "=== class: $klass ($hint) ==="
echo

inc=(--type-add 'src:*.{rs,go,py,ts,tsx,js,jsx,mjs,cjs,java,kt,swift,c,h,cc,cpp,hpp,cs,rb,php,zig,ex,exs,m,mm,scala,sh,bash}')
inc+=(-t src)
excl=(--glob '!**/test/**' --glob '!**/tests/**' --glob '!**/*.test.*' --glob '!**/*_test.*'
      --glob '!**/vendor/**' --glob '!**/node_modules/**' --glob '!**/dist/**' --glob '!**/build/**'
      --glob '!**/bench/**' --glob '!**/results/**' --glob '!**/fixtures/**' --glob '!**/testdata/**'
      --glob '!**/generated/**' --glob '!**/*.min.*')

echo "--- candidate sites ---"
if ! rg -n --no-heading "${inc[@]}" "${excl[@]}" "$pat" . 2>/dev/null | head -60; then
  rc=${PIPESTATUS[0]}
  if [[ $rc -ne 0 && $rc -ne 1 ]]; then
    echo "rg failed (exit $rc)" >&2
    exit 1
  fi
fi
echo
echo "--- counts by directory ---"
# class-mine: portable directory counts (BSD xargs has no -r).
rg -l "${inc[@]}" "${excl[@]}" "$pat" . 2>/dev/null | while IFS= read -r f; do dirname "$f"; done | sort | uniq -c | sort -rn | head -12
echo
echo "For each candidate, before writing code, state in one sentence:"
echo "  file:line | the input that triggers it | the wrong output | the test that proves it"
echo "Drop any candidate you cannot complete that sentence for."
