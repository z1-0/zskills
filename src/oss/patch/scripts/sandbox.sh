#!/usr/bin/env bash
# sandbox.sh — run a command inside a bubblewrap sandbox.
#
# No hardcoded bind recipe: probes this host's filesystem layout at runtime
# and assembles the bind list from what actually exists, so it works on
# NixOS, glibc distros, and anything in between without edits.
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
#   --bind SRC[=DST]  Extra bind, repeatable. Default rw.
#   --ro-bind SRC[=DST]  Extra read-only bind, repeatable.
#   --die-with-parent Kill the sandbox when this script's parent exits.
#   --dry-run         Print the assembled bwrap invocation, do not run.
#
# Exit codes: 0 ok, 2 usage, 3 bwrap not found, bwrap's own exit code otherwise.
set -euo pipefail

usage() { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; }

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
    --bind) shift; extra_binds+=(--bind "$1") ;;
    --ro-bind) shift; extra_binds+=(--ro-bind "$1") ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ $# -eq 0 ]]; then
  echo "no command given after --" >&2; usage >&2; exit 2
fi
cmd=( "$@" )

# --- locate bwrap: common locations first, then PATH ---
bwrap=""
for candidate in \
  /etc/profiles/per-user/${USER:-$(id -un)}/bin/bwrap \
  /run/current-system/sw/bin/bwrap \
  /usr/bin/bwrap \
  /usr/local/bin/bwrap; do
  if [[ -x $candidate ]]; then bwrap=$candidate; break; fi
done
if [[ -z $bwrap ]]; then
  bwrap=$(command -v bwrap 2>/dev/null || true)
fi
if [[ -z $bwrap ]]; then
  echo "sandbox.sh: bwrap not found. Install bubblewrap (apt/nix/home-manager)." >&2
  exit 3
fi

# --- probe the host layout and assemble the recipe ---
binds=()
for root in /nix /usr /lib /lib64 /bin /sbin /opt /run; do
  [[ -d $root ]] && binds+=(--ro-bind "$root" "$root")
done
# /dev and /proc are synthesized, not bound: minimal device set and procfs.
[[ -d /dev ]] && binds+=(--dev /dev)
[[ -d /proc ]] && binds+=(--proc /proc)
# Per-file binds: these exist on most systems, bind them only if present.
for f in /etc/resolv.conf /etc/localtime /etc/hosts /etc/nsswitch.conf; do
  [[ -e $f ]] && binds+=(--ro-bind "$f" "$f")
done

if [[ $host_tmp -eq 1 ]]; then
  binds+=(--bind /tmp /tmp)
else
  binds+=(--tmpfs /tmp)
fi

# Home tmpfs must come after /tmp is mounted: bwrap creates the nested
# mount point itself, so no host path is involved.
if [[ $home_mode -eq 1 ]]; then
  sb_home=/tmp/home
  binds+=(--tmpfs "$sb_home")
  export HOME="$sb_home"
  export XDG_CACHE_HOME="$sb_home/.cache"
  export XDG_CONFIG_HOME="$sb_home/.config"
  export XDG_STATE_HOME="$sb_home/.local/state"
fi

args=( "$bwrap" --unshare-all )
[[ $die_with_parent -eq 1 ]] && args+=(--die-with-parent)
args+=( "${binds[@]}" "${extra_binds[@]}" )
if [[ $unset_tokens -eq 1 ]]; then
  args+=( --unsetenv GH_TOKEN --unsetenv GITHUB_TOKEN )
fi
args+=( -- "${cmd[@]}" )

if [[ $dry_run -eq 1 ]]; then
  printf '%q ' "${args[@]}"; echo
  exit 0
fi

exec "${args[@]}"
