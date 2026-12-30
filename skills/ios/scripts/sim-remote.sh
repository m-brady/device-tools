#!/usr/bin/env bash
#
# Drive the shared iOS Simulator from any project, through `~/bin/sim` on the Mac that
# runs it (see README.md).
#
# Usage:
#   sim-remote.sh <sim arguments>            run `sim` (boot, run, screenshot, openurl, install,
#                                            claim, release, release-session, who, stats)
#   sim-remote.sh pull <remote path> [dir]   copy a file back from the host; prints its local path
#
# With SIM_HOST unset it runs `~/bin/sim` on this Mac, and the holder is the git top level
# of the working directory. With SIM_HOST set it runs `sim` over SSH: one host is used as
# is, and of several (space-separated) the first that answers. The holder is then a folder
# on the host named for this machine and this checkout,
# ~/.local/state/sim/holders/<machine>-<checkout>-<path hash>. A screenshot comes back as a
# local path, under ${SIM_LOCAL_DIR:-$TMPDIR/sim-remote}. The exit status is sim's: 0 ok,
# 1 failed or busy lock, 2 usage, 3 another holder has the lease, 4 kept claim, 124 or
# 137 time limit. 255: the host cannot be reached.
set -euo pipefail

CARRIED_VARS="CLAUDE_CODE_SESSION_ID SIM_TIMEOUT SIM_BOOT_TIMEOUT SIM_DEVICE"

usage() {
  sed -n '6,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

[ $# -gt 0 ] || usage

# bash 3.2's %q leaves a leading ~ or = bare, and zsh expands both (=ls is /bin/ls).
q() {
  local s
  s=$(printf '%q' "$1")
  case "$s" in "~"* | "="*) s="\\$s" ;; esac
  printf '%s' "$s"
}

local_name() {
  scutil --get LocalHostName 2>/dev/null || hostname -s
}

artifact_base() {
  local base="${SIM_LOCAL_DIR:-${TMPDIR:-/tmp}/sim-remote}"
  mkdir -p "$base"
  (cd -P "$base" && pwd)
}

checkout_dir() {
  git rev-parse --show-toplevel 2>/dev/null || pwd -P
}

# --- On this Mac ------------------------------------------------------------------------

local_pull() {
  local path="$1" dir="${2:-}" src
  case "$path" in
    /*) src=$path ;;
    *) src="${SIM_HOLDER:-$(checkout_dir)}/$path" ;;
  esac
  [ -f "$src" ] || { echo "sim-remote: no such file: $src" >&2; exit 1; }
  [ -n "$dir" ] || dir="$(artifact_base)/$(basename "$(dirname "$src")")"
  mkdir -p "$dir"
  cp "$src" "$dir/"
  echo "$(cd -P "$dir" && pwd)/$(basename "$src")"
}

if [ -z "${SIM_HOST:-}" ]; then
  if [ "$1" = pull ]; then
    [ $# -ge 2 ] && [ $# -le 3 ] || usage
    shift
    local_pull "$@"
    exit 0
  fi
  exec "$HOME/bin/sim" "$@"
fi

# --- Over SSH --------------------------------------------------------------------------

host() {
  local h hosts
  read -r -a hosts <<<"$SIM_HOST"
  if [ "${#hosts[@]}" -eq 1 ]; then
    echo "${hosts[0]}"
    return
  fi
  for h in "${hosts[@]}"; do
    if ssh -n -o ConnectTimeout=5 "$h" true 2>/dev/null; then
      echo "$h"
      return
    fi
  done
  echo "sim-remote: cannot reach any of: $SIM_HOST" >&2
  return 1
}

# One holder per local checkout, so subagents in it share its lease.
holder_name() {
  local root digest
  root=$(checkout_dir) || return 1
  digest=$(printf '%s' "$root" | shasum -a 256) || return 1
  printf '%s-%s-%.16s' "$(local_name)" "$(basename "$root")" "$digest" | tr -c 'A-Za-z0-9._-' '-'
}

HOLDER_NAME=$(holder_name)
HOLDER_REL=".local/state/sim/holders/$HOLDER_NAME"

# The command for the host's login shell: make the holder, run sim, prune old run folders.
remote_command() {
  local cmd a v pre=""
  for v in $CARRIED_VARS; do
    [ -z "${!v:-}" ] || pre="$pre$v=$(q "${!v}") "
  done
  cmd="h=\"\$HOME/$HOLDER_REL\"; mkdir -p \"\$h\" || exit 1; SIM_HOLDER=\"\$h\" $pre\"\$HOME/bin/sim\""
  for a in "$@"; do cmd="$cmd $(q "$a")"; done
  cmd="$cmd; s=\$?"
  case "$1" in
    run | screenshot | openurl | boot)
      cmd="$cmd; find \"\$h/.sim-artifacts\" -mindepth 1 -maxdepth 1 -type d -mtime +7 -exec rm -rf {} + >/dev/null 2>&1"
      ;;
  esac
  # shellcheck disable=SC2016 # $s expands on the host
  printf '%s; exit $s' "$cmd"
}

# The keepalive is for `claim --wait`, which can print nothing for 2 hours.
at_host() {
  ssh -n -o ServerAliveInterval=30 "$HOST" "zsh -lc $(printf '%q' "$(remote_command "$@")")"
}

# scp reads a relative remote path from the home folder.
cmd_pull() {
  local path="$1" dir="${2:-}"
  case "$path" in
    /*) ;;
    *) path="$HOLDER_REL/$path" ;;
  esac
  [ -n "$dir" ] || dir="$(artifact_base)/$(basename "$(dirname "$path")")"
  mkdir -p "$dir"
  scp -q "$HOST:$path" "$dir/" || { echo "sim-remote: could not copy $path from $HOST" >&2; exit 1; }
  echo "$(cd -P "$dir" && pwd)/$(basename "$path")"
}

# sim prints the PNG's path on the host as its last line; bring the file back.
cmd_screenshot() {
  local out status=0 remote dir
  out=$(at_host "$@") || status=$?
  if [ "$status" -ne 0 ]; then
    [ -z "$out" ] || printf '%s\n' "$out"
    exit "$status"
  fi
  remote=$(printf '%s\n' "$out" | tail -1)
  case "$remote" in
    /*.png) ;;
    *)
      printf '%s\n' "$out"
      echo "sim-remote: sim printed no screenshot path" >&2
      exit 1
      ;;
  esac
  printf '%s\n' "$out" | sed '$d'
  dir="$(artifact_base)/$(basename "$(dirname "$remote")")"
  mkdir -p "$dir"
  scp -q "$HOST:$remote" "$dir/screenshot.png" \
    || { echo "sim-remote: could not copy $remote from $HOST" >&2; exit 1; }
  echo "$(cd -P "$dir" && pwd)/screenshot.png"
}

HOST=$(host) || exit 255
case "$1" in
  pull)
    [ $# -ge 2 ] && [ $# -le 3 ] || usage
    shift
    cmd_pull "$@"
    ;;
  screenshot) cmd_screenshot "$@" ;;
  *)
    status=0
    at_host "$@" || status=$?
    exit "$status"
    ;;
esac
