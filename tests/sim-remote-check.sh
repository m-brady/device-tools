#!/usr/bin/env bash
#
# Tests skills/ios/scripts/sim-remote.sh with no network, no host and no simulator. Fake ssh,
# scp and scutil record their arguments; the fake ssh runs the remote command through two
# real zsh layers, as the host would, against a fake `~/bin/sim` in a temporary home.
# Usage: bash tests/remote-check.sh. One PASS or FAIL line per case; exits 1 on any FAIL.
set -u

HERE=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)
W="$HERE/../skills/ios/scripts/sim-remote.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/remote-check.XXXXXX")
T=$(cd -P "$T" && pwd)
trap 'rm -rf "$T"' EXIT

unset SIM_HOST SIM_LOCAL_DIR CLAUDE_CODE_SESSION_ID SIM_TIMEOUT SIM_BOOT_TIMEOUT SIM_DEVICE SIM_HOLDER
HOST_HOME="$T/hosthome"
LAPTOP_TMP="$T/laptoptmp"
mkdir -p "$T/bin" "$T/hostbin" "$HOST_HOME/bin" "$LAPTOP_TMP"

# --- Fakes -----------------------------------------------------------------------------

cat > "$T/bin/scutil" <<'EOF'
#!/bin/bash
[ "$*" = "--get LocalHostName" ] || exit 1
echo "$FAKE_LOCALNAME"
EOF

# A real ssh never forwards the local environment, hence env -i.
cat > "$T/bin/ssh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_T/ssh.log"
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
h=$1; shift
case " $FAKE_REACHABLE " in
  *" $h "*) ;;
  *) echo "ssh: connect to host $h: refused" >&2; exit 255 ;;
esac
if [ "$*" = true ]; then
  echo "$h" >> "$FAKE_T/probe.log"
  exit 0
fi
echo "$h" >> "$FAKE_T/calls.log"
printf '%s' "$1" > "$FAKE_T/remote.cmd"
exec env -i HOME="$FAKE_HOST_HOME" PATH="$FAKE_T/hostbin:/usr/bin:/bin" /bin/zsh -f -c "$1"
EOF

cat > "$T/hostbin/zsh" <<'EOF'
#!/bin/bash
[ "$1" = -lc ] || { echo "fake zsh: expected -lc, got $1" >&2; exit 99; }
exec /bin/zsh -f -c "$2"
EOF

cat > "$T/bin/scp" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FAKE_T/scp.log"
[ -z "${FAKE_SCP_FAIL:-}" ] || exit 1
[ "$1" = -q ] || exit 9
src=${2#*:}
case "$src" in /*) ;; *) src="$FAKE_HOST_HOME/$src" ;; esac
cp "$src" "$3"
EOF

# The fake sim records what reached it, and exits with the status in ~/sim-exit.
cat > "$HOST_HOME/bin/sim" <<'EOF'
#!/bin/bash
{
  echo "HOLDER=${SIM_HOLDER-<unset>}"
  for v in CLAUDE_CODE_SESSION_ID SIM_TIMEOUT SIM_BOOT_TIMEOUT SIM_DEVICE; do
    echo "$v=${!v-<unset>}"
  done
  echo "ARGC=$#"
  for a in "$@"; do printf 'ARG<%s>\n' "$a"; done
} > "$HOME/sim-record.txt"
status=$(cat "$HOME/sim-exit" 2>/dev/null || echo 0)
if [ "$status" -eq 0 ] && [ "${1:-}" = screenshot ]; then
  d="$SIM_HOLDER/.sim-artifacts/shot-20261211-101010-42"
  mkdir -p "$d"
  echo "png bytes" > "$d/screenshot.png"
  echo "a line before the path"
  echo "$d/screenshot.png"
fi
[ "$status" -eq 0 ] || echo "fake sim: exit $status" >&2
exit "$status"
EOF
chmod +x "$T/bin/"* "$T/hostbin/"* "$HOST_HOME/bin/sim"

# --- Helpers ---------------------------------------------------------------------------

FAILS=0
pass() { echo "PASS $1"; }
fail() {
  echo "FAIL $1"
  [ -z "${2:-}" ] || printf '  %s\n' "$2"
  FAILS=$((FAILS + 1))
}

reset() {
  rm -f "$T"/*.log "$T/remote.cmd" "$HOST_HOME/sim-record.txt" "$HOST_HOME/sim-exit"
  rm -rf "$HOST_HOME/.local" "${LAPTOP_TMP:?}"/*
}

# w DIR [VAR=VALUE...] -- ARGS: runs the wrapper from DIR; sets OUT, ERR and STATUS.
w() {
  local dir=$1 envs=()
  shift
  while [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  STATUS=0
  (cd "$dir" && env PATH="$T/bin:$PATH" TMPDIR="$LAPTOP_TMP" FAKE_T="$T" \
    FAKE_HOST_HOME="$HOST_HOME" FAKE_LOCALNAME="${LOCALNAME:-Laptop Air}" \
    FAKE_REACHABLE="${REACHABLE:-hosta hostb}" SIM_HOST="${SIMHOST-hosta hostb}" ${envs[@]+"${envs[@]}"} \
    bash "$W" "$@") > "$T/out" 2> "$T/err" || STATUS=$?
  OUT=$(cat "$T/out")
  ERR=$(cat "$T/err")
}

rec() { cat "$HOST_HOME/sim-record.txt" 2>/dev/null; }
rec_line() { rec | grep "^$1=" | head -1 | cut -d= -f2-; }
lines() { [ -f "$1" ] && tr '\n' ' ' < "$1" | sed 's/ $//'; }

REPO="$T/work/my repo's (wt)"
mkdir -p "$REPO/sub/dir" "$T/plain dir"
git -C "$REPO" init -q
HOLDERS="$HOST_HOME/.local/state/sim/holders"
digest() { printf '%s' "$1" | shasum -a 256 | cut -c1-16; }
HOLDER="$HOLDERS/Laptop-Air-my-repo-s--wt--$(digest "$REPO")"
other="$T/other/$(basename "$REPO")"
mkdir -p "$other"
git -C "$other" init -q
reset
w "$other" -- who
if [ "$(rec_line HOLDER)" = "$HOLDERS/Laptop-Air-my-repo-s--wt--$(digest "$other")" ] && [ "$(rec_line HOLDER)" != "$HOLDER" ]; then
  pass "same basename in another checkout gets its own lease"
else
  fail "distinct checkout holders" "$(rec_line HOLDER)"
fi

# --- Host choice -----------------------------------------------------------------------

reset
REACHABLE="custom" SIMHOST=custom w "$REPO" -- who
if [ "$STATUS" -eq 0 ] && [ "$(lines "$T/calls.log")" = custom ] && [ ! -f "$T/probe.log" ]; then
  pass "one SIM_HOST is used as is, with no probe"
else
  fail "one SIM_HOST is used as is, with no probe" "status=$STATUS calls=$(lines "$T/calls.log") probes=$(lines "$T/probe.log")"
fi

reset
REACHABLE="hosta hostb" w "$REPO" -- who
if [ "$(lines "$T/probe.log")" = hosta ] && [ "$(lines "$T/calls.log")" = hosta ] \
  && grep -q -- '-o ConnectTimeout=5 hosta true' "$T/ssh.log"; then
  pass "the first host is probed first and used"
else
  fail "the first host is probed first and used" "probes=$(lines "$T/probe.log") calls=$(lines "$T/calls.log")"
fi

reset
REACHABLE="hostb" w "$REPO" -- who
if [ "$STATUS" -eq 0 ] && [ "$(lines "$T/calls.log")" = hostb ] \
  && grep -q -- 'ConnectTimeout=5 hosta true' "$T/ssh.log"; then
  pass "falls back to the second host when the first is unreachable"
else
  fail "falls back to the second host when the first is unreachable" "status=$STATUS calls=$(lines "$T/calls.log")"
fi

reset
REACHABLE="none" w "$REPO" -- who
if [ "$STATUS" -eq 255 ] && [ ! -f "$T/calls.log" ] && printf '%s' "$ERR" | grep -q 'cannot reach any of'; then
  pass "neither host reachable: exit 255, nothing run"
else
  fail "neither host reachable: exit 255, nothing run" "status=$STATUS err=$ERR"
fi

# --- Holder ----------------------------------------------------------------------------

reset
w "$REPO/sub/dir" -- who
if [ "$(rec_line HOLDER)" = "$HOLDER" ] && [ -d "$HOLDER" ]; then
  pass "holder is <host>-<git top level>, sanitized, and created"
else
  fail "holder is <host>-<git top level>, sanitized, and created" "got $(rec_line HOLDER)"
fi

reset
w "$T/plain dir" -- who
if [ "$(rec_line HOLDER)" = "$HOLDERS/Laptop-Air-plain-dir-$(digest "$T/plain dir")" ] && [ -d "$HOLDERS/Laptop-Air-plain-dir-$(digest "$T/plain dir")" ]; then
  pass "outside git, holder uses the working directory's name"
else
  fail "outside git, holder uses the working directory's name" "got $(rec_line HOLDER)"
fi

# --- Quoting ---------------------------------------------------------------------------

NL=$'line one\nline two'
# shellcheck disable=SC2016,SC2088 # literals, on purpose
ARGS=(run navigator.py --find-text "it's a \"test\"" "\$(touch $T/pwned)" '`id`'
  '~/x' '=ls' 'a  b   c' '' "$NL" '{art}/x.png' '*' 'semi;colon' '\back\slash' "tab	x" '!bang' '$HOME')
reset
w "$REPO" -- "${ARGS[@]}"
expected=$({
  echo "ARGC=${#ARGS[@]}"
  for a in "${ARGS[@]}"; do printf 'ARG<%s>\n' "$a"; done
})
got=$(rec | sed -n '/^ARGC=/,$p')
if [ "$STATUS" -eq 0 ] && [ "$got" = "$expected" ]; then
  pass "arguments with spaces, quotes and shell syntax arrive intact"
else
  fail "arguments with spaces, quotes and shell syntax arrive intact" "$(diff <(printf '%s\n' "$expected") <(printf '%s\n' "$got") | head -10 | tr '\n' '|')"
fi

# --- Environment -----------------------------------------------------------------------

reset
w "$REPO" "CLAUDE_CODE_SESSION_ID=sess 'one'" SIM_TIMEOUT=300 SIM_BOOT_TIMEOUT=240 "SIM_DEVICE=My iPhone" -- who
if [ "$(rec_line CLAUDE_CODE_SESSION_ID)" = "sess 'one'" ] && [ "$(rec_line SIM_TIMEOUT)" = 300 ] \
  && [ "$(rec_line SIM_BOOT_TIMEOUT)" = 240 ] && [ "$(rec_line SIM_DEVICE)" = "My iPhone" ]; then
  pass "CLAUDE_CODE_SESSION_ID, SIM_TIMEOUT, SIM_BOOT_TIMEOUT and SIM_DEVICE cross the hop"
else
  fail "CLAUDE_CODE_SESSION_ID, SIM_TIMEOUT, SIM_BOOT_TIMEOUT and SIM_DEVICE cross the hop" "$(rec | head -5 | tr '\n' '|')"
fi

reset
w "$REPO" -- who
if [ "$(rec_line SIM_TIMEOUT)" = "<unset>" ] && [ "$(rec_line SIM_DEVICE)" = "<unset>" ] \
  && [ "$(rec_line CLAUDE_CODE_SESSION_ID)" = "<unset>" ]; then
  pass "unset variables stay unset on the host"
else
  fail "unset variables stay unset on the host" "$(rec | head -5 | tr '\n' '|')"
fi

# --- Exit status -----------------------------------------------------------------------

for code in 3 124; do
  reset
  echo "$code" > "$HOST_HOME/sim-exit"
  w "$REPO" -- run screen_mapper.py
  if [ "$STATUS" -eq "$code" ] && printf '%s' "$ERR" | grep -q "fake sim: exit $code"; then
    pass "exit $code and sim's stderr pass through"
  else
    fail "exit $code and sim's stderr pass through" "status=$STATUS err=$ERR"
  fi
done

# --- Screenshot ------------------------------------------------------------------------

reset
w "$REPO" "SIM_LOCAL_DIR=$T/shots" -- screenshot half
want="$T/shots/shot-20261211-101010-42/screenshot.png"
if [ "$STATUS" -eq 0 ] && [ "$(printf '%s\n' "$OUT" | tail -1)" = "$want" ] \
  && [ "$(cat "$want" 2>/dev/null)" = "png bytes" ] \
  && [ "$(printf '%s\n' "$OUT" | head -1)" = "a line before the path" ] \
  && grep -q "^-q hosta:$HOLDER/.sim-artifacts/shot-20261211-101010-42/screenshot.png " "$T/scp.log"; then
  pass "screenshot is copied to SIM_LOCAL_DIR and its local path printed last"
else
  fail "screenshot is copied to SIM_LOCAL_DIR and its local path printed last" "status=$STATUS out=$OUT scp=$(lines "$T/scp.log")"
fi

reset
w "$REPO" -- screenshot
want="$LAPTOP_TMP/sim-remote/shot-20261211-101010-42/screenshot.png"
if [ "$STATUS" -eq 0 ] && [ "$(printf '%s\n' "$OUT" | tail -1)" = "$want" ] && [ -f "$want" ]; then
  pass "screenshot defaults to \$TMPDIR/sim-remote"
else
  fail "screenshot defaults to \$TMPDIR/sim-remote" "status=$STATUS out=$OUT"
fi

reset
echo 1 > "$HOST_HOME/sim-exit"
w "$REPO" "SIM_LOCAL_DIR=$T/shots-fail" -- screenshot
if [ "$STATUS" -eq 1 ] && [ ! -f "$T/scp.log" ] && [ ! -e "$T/shots-fail" ] \
  && printf '%s' "$ERR" | grep -q "fake sim: exit 1"; then
  pass "a failed screenshot copies nothing and keeps its status"
else
  fail "a failed screenshot copies nothing and keeps its status" "status=$STATUS scp=$(lines "$T/scp.log")"
fi

reset
echo 3 > "$HOST_HOME/sim-exit"
w "$REPO" -- screenshot
if [ "$STATUS" -eq 3 ] && [ ! -f "$T/scp.log" ]; then
  pass "a refused screenshot exits 3 and copies nothing"
else
  fail "a refused screenshot exits 3 and copies nothing" "status=$STATUS"
fi

reset
w "$REPO" "SIM_LOCAL_DIR=$T/shots" FAKE_SCP_FAIL=1 -- screenshot
if [ "$STATUS" -eq 1 ] && printf '%s' "$ERR" | grep -q 'could not copy'; then
  pass "a failed copy exits 1"
else
  fail "a failed copy exits 1" "status=$STATUS err=$ERR"
fi

# --- Pull ------------------------------------------------------------------------------

reset
mkdir -p "$HOLDER/.sim-artifacts/run-1"
echo crop > "$HOLDER/.sim-artifacts/run-1/crop.png"
w "$REPO" "SIM_LOCAL_DIR=$T/pulled" -- pull .sim-artifacts/run-1/crop.png
want="$T/pulled/run-1/crop.png"
if [ "$STATUS" -eq 0 ] && [ "$OUT" = "$want" ] && [ "$(cat "$want" 2>/dev/null)" = crop ] \
  && grep -q "^-q hosta:.local/state/sim/holders/${HOLDER##*/}/.sim-artifacts/run-1/crop.png " "$T/scp.log"; then
  pass "pull of a path relative to the holder"
else
  fail "pull of a path relative to the holder" "status=$STATUS out=$OUT scp=$(lines "$T/scp.log") err=$ERR"
fi

reset
mkdir -p "$HOST_HOME/elsewhere"
echo log > "$HOST_HOME/elsewhere/a.txt"
w "$REPO" -- pull "$HOST_HOME/elsewhere/a.txt" "$T/into"
if [ "$STATUS" -eq 0 ] && [ "$OUT" = "$T/into/a.txt" ] && [ "$(cat "$T/into/a.txt" 2>/dev/null)" = log ] \
  && [ ! -f "$T/calls.log" ]; then
  pass "pull of an absolute path into a given folder, with no sim call"
else
  fail "pull of an absolute path into a given folder, with no sim call" "status=$STATUS out=$OUT"
fi

reset
w "$REPO" -- pull
if [ "$STATUS" -eq 2 ] && [ ! -f "$T/scp.log" ]; then
  pass "pull with no path is a usage error"
else
  fail "pull with no path is a usage error" "status=$STATUS"
fi

# --- No SIM_HOST ------------------------------------------------------------------------

reset
echo 3 > "$HOST_HOME/sim-exit"
SIMHOST="" w "$REPO" HOME="$HOST_HOME" "SIM_TIMEOUT=90" -- claim 5 "a reason with spaces"
if [ "$STATUS" -eq 3 ] && [ ! -f "$T/ssh.log" ] && [ "$(rec_line HOLDER)" = "<unset>" ] \
  && [ "$(rec_line SIM_TIMEOUT)" = 90 ] && [ "$(rec | grep '^ARG<' | tr '\n' '|')" = "ARG<claim>|ARG<5>|ARG<a reason with spaces>|" ]; then
  pass "no SIM_HOST: ~/bin/sim runs directly, no SSH, sim picks the holder, status kept"
else
  fail "no SIM_HOST: ~/bin/sim runs directly, no SSH, sim picks the holder, status kept" "status=$STATUS ssh=$(lines "$T/ssh.log") $(rec | tr '\n' '|')"
fi

reset
mkdir -p "$REPO/.sim-artifacts/run-2"
echo here > "$REPO/.sim-artifacts/run-2/x.json"
SIMHOST="" w "$REPO" HOME="$HOST_HOME" "SIM_LOCAL_DIR=$T/hostpull" -- pull .sim-artifacts/run-2/x.json
if [ "$STATUS" -eq 0 ] && [ "$OUT" = "$T/hostpull/run-2/x.json" ] && [ -f "$T/hostpull/run-2/x.json" ] \
  && [ ! -f "$T/ssh.log" ] && [ ! -f "$T/scp.log" ]; then
  pass "no SIM_HOST: pull copies locally, relative to the git top level"
else
  fail "no SIM_HOST: pull copies locally, relative to the git top level" "status=$STATUS out=$OUT err=$ERR"
fi
rm -rf "$REPO/.sim-artifacts"

# --- Prune -----------------------------------------------------------------------------

for c in run screenshot openurl boot who claim release install stats release-session; do
  reset
  w "$REPO" -- "$c"
  has=no
  grep -q -- '-mtime' "$T/remote.cmd" 2>/dev/null && has=yes
  case "$c" in run | screenshot | openurl | boot) want=yes ;; *) want=no ;; esac
  if [ "$has" = "$want" ]; then
    pass "prune present for $c: $want"
  else
    fail "prune present for $c: $want" "got $has"
  fi
done

reset
mkdir -p "$HOLDER/.sim-artifacts/run-old/inner" "$HOLDER/.sim-artifacts/run-new"
touch "$HOLDER/.sim-artifacts/old-file"
touch -t 202001010000 "$HOLDER/.sim-artifacts/run-old" "$HOLDER/.sim-artifacts/old-file"
echo 3 > "$HOST_HOME/sim-exit"
w "$REPO" -- boot
if [ "$STATUS" -eq 3 ] && [ ! -e "$HOLDER/.sim-artifacts/run-old" ] && [ -d "$HOLDER/.sim-artifacts/run-new" ] \
  && [ -f "$HOLDER/.sim-artifacts/old-file" ]; then
  pass "prune removes only old run folders and keeps sim's exit status"
else
  fail "prune removes only old run folders and keeps sim's exit status" "status=$STATUS $(find "$HOLDER/.sim-artifacts" -mindepth 1 -maxdepth 1 | tr '\n' ' ')"
fi

reset
w "$REPO" -- run screen_mapper.py
if [ "$STATUS" -eq 0 ] && [ ! -e "$HOLDER/.sim-artifacts" ]; then
  pass "prune with no artifacts folder keeps exit 0"
else
  fail "prune with no artifacts folder keeps exit 0" "status=$STATUS err=$ERR"
fi

# --- A long wait -----------------------------------------------------------------------

reset
w "$REPO" -- claim --wait 20 "my check"
if [ "$STATUS" -eq 0 ] && grep -q -- '-o ServerAliveInterval=[0-9]* hosta zsh' "$T/ssh.log" \
  && rec | grep -qx 'ARG<--wait>' && rec | grep -qx 'ARG<my check>'; then
  pass "claim --wait reaches sim, over a connection with a keepalive"
else
  fail "claim --wait reaches sim, over a connection with a keepalive" "status=$STATUS ssh=$(lines "$T/ssh.log") $(rec | tr '\n' '|')"
fi

# --- Usage -----------------------------------------------------------------------------

reset
w "$REPO" --
if [ "$STATUS" -eq 2 ] && printf '%s' "$ERR" | grep -q 'sim-remote.sh pull' && [ ! -f "$T/ssh.log" ]; then
  pass "no arguments: usage and exit 2"
else
  fail "no arguments: usage and exit 2" "status=$STATUS err=$ERR"
fi

if [ -e "$T/pwned" ]; then
  fail "no argument was run as a command" "$T/pwned exists"
fi

echo
if [ "$FAILS" -eq 0 ]; then
  echo "All passed."
else
  echo "$FAILS failed."
  exit 1
fi
