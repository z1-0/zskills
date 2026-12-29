#!/usr/bin/env bash
# sandbox.sh — run a command inside a bubblewrap sandbox.
#
# System paths are bound read-only via bwrap's --ro-bind-try, so hosts with
# different layouts (NixOS, glibc distros) work without path probing in bash.
#
# Usage:
#   sandbox.sh [options] -- <command> [args...]
#
# Options:
#   --home            Mount an ephemeral tmpfs HOME at /tmp/home inside the
#                     sandbox (plus XDG dirs). Everything written there
#                     vanishes with the sandbox.
#   --unset-tokens    Blank GH_TOKEN / GITHUB_TOKEN inside the sandbox.
#                     Required policy for running untrusted repo tests.
#   --host-tmp        Bind the host /tmp instead of mounting an ephemeral
#                     tmpfs (default: tmpfs, so /tmp writes leave no trace).
#   --bind SRC[=DST]  Extra rw bind, repeatable (SRC=SRC when DST omitted;
#                     bwrap's two-arg form SRC DEST also works).
#   --ro-bind SRC[=DST]  Extra read-only bind, repeatable.
#   --die-with-parent Kill the sandbox when this script's parent exits.
#   --dry-run         Print the assembled bwrap invocation, do not run.
#
# Exit codes: 0 ok, 2 usage, 3 bwrap not found, bwrap's own exit code otherwise.
set -euo pipefail

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; }

home_mode=0
unset_tokens=0
host_tmp=0
die_with_parent=0
dry_run=0
extra_binds=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --home) home_mode=1; shift ;;
    --unset-tokens) unset_tokens=1; shift ;;
    --host-tmp) host_tmp=1; shift ;;
    --die-with-parent) die_with_parent=1; shift ;;
    --dry-run) dry_run=1; shift ;;
    --bind|--ro-bind)
      opt=$1; shift
      if [[ $# -eq 0 ]]; then
        echo "missing argument for $opt" >&2; exit 2
      fi
      if [[ "$1" == *=* ]]; then
        src=${1%%=*}; dst=${1#*=}
      elif [[ $# -ge 2 && "$2" != --* ]]; then
        src=$1; dst=$2; shift
      else
        src=$1; dst=$1
      fi
      extra_binds+=("$opt" "$src" "$dst"); shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ $# -eq 0 ]]; then
  echo "no command given after --" >&2; usage >&2; exit 2
fi

bwrap=$(command -v bwrap 2>/dev/null || true)
if [[ -z $bwrap ]]; then
  echo "sandbox.sh: bwrap not found. Install bubblewrap (apt/nix/home-manager)." >&2
  exit 3
fi

# Keep the caller's working directory visible and current inside the sandbox:
# --tmpfs /tmp would otherwise hide workspaces cloned under /tmp.
workdir=$(pwd -P)

args=( "$bwrap" --unshare-all )
[[ $die_with_parent -eq 1 ]] && args+=(--die-with-parent)
for p in /nix /usr /lib /lib64 /bin /sbin /opt /run /etc; do
  args+=(--ro-bind-try "$p" "$p")
done
args+=(--dev /dev --proc /proc)
if [[ $host_tmp -eq 1 ]]; then
  args+=(--bind /tmp /tmp)
else
  args+=(--tmpfs /tmp)
fi
# Bind workspace after /tmp so it sits on top of a tmpfs /tmp.
args+=(--bind "$workdir" "$workdir" --chdir "$workdir")
if [[ $home_mode -eq 1 ]]; then
  # HOME tmpfs also comes after /tmp.
  args+=(--tmpfs /tmp/home
         --setenv HOME /tmp/home
         --setenv XDG_CACHE_HOME /tmp/home/.cache
         --setenv XDG_CONFIG_HOME /tmp/home/.config
         --setenv XDG_STATE_HOME /tmp/home/.local/state)
fi
if [[ $unset_tokens -eq 1 ]]; then
  args+=(--unsetenv GH_TOKEN --unsetenv GITHUB_TOKEN)
fi
args+=( "${extra_binds[@]}" -- "$@" )

if [[ $dry_run -eq 1 ]]; then
  printf '%q ' "${args[@]}"; echo
  exit 0
fi

exec "${args[@]}"
