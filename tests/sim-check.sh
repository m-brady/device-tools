#!/usr/bin/env bash
# shellcheck disable=SC2016
#
# Tests bin/sim without a simulator, on any Mac:
#
#   bash tests/sim-check.sh
#
# A copy of bin/sim and sim/ in a temporary folder, called through a link as ~/bin/sim
# is. SIM_STATE_DIR moves the lock, the lease and the log there, SIM_PATH_PREFIX keeps
# the login PATH out, and fake xcrun, idb and pkill record their arguments. The interop
# cases run an older copy of this tool (who, claim and release only, which touch no device)
# on the same state folder, as a checkout that has not been updated does. They need its path
# in OLD_SIM_SH and its state files' name in OLD_SIM_NAME, and are skipped without them.
# idle-shutdown has its own test, tests/sim-idle-check.sh.
set -uo pipefail

# With no argument the parts run at the same time, each with its own temporary folder, and
# their results are printed in order. `sim-check.sh <part>` runs one.
PARTS="calls waiting handover limits log safari settings"
PART=${1:-}
if [ -z "$PART" ]; then
  OUT=$(mktemp -d "${TMPDIR:-/tmp}/sim-check-parts.XXXXXX") || exit 1
  # A part that hangs is ended after 3 minutes, and then has no totals line.
  for part in $PARTS; do
    /usr/bin/perl -e 'alarm 180; exec @ARGV' bash "$0" "$part" > "$OUT/$part" 2>&1 &
  done
  wait
  passed=0 failed=0
  for part in $PARTS; do
    echo "== $part"
    cat "$OUT/$part"
    totals=$(tail -1 "$OUT/$part" | sed -nE 's/^([0-9]+) passed, ([0-9]+) failed\.$/\1 \2/p')
    [ -n "$totals" ] || { echo "FAIL  the part \"$part\" did not finish"; totals="0 1"; }
    passed=$((passed + ${totals% *})) failed=$((failed + ${totals##* }))
  done
  rm -r "$OUT"
  echo "All parts: $passed passed, $failed failed."
  [ "$failed" -eq 0 ]
  exit
fi
case " $PARTS " in *" $PART "*) ;; *) echo "usage: sim-check.sh [$PARTS]" >&2; exit 2 ;; esac

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
# The interpreter itself: a version manager's shim does not run with the short PATH below.
REAL_PY=$(python3 -c 'import sys; print(sys.executable)' 2>/dev/null || true)
REAL_TIMEOUT=$(command -v timeout || true)

# Each step checked on its own: bash 3.2 runs `cd ""` as a no-op that succeeds, so a
# failed mktemp inside one $(cd ...) would set WORK to this folder for the rm -r below.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/sim-check.XXXXXX") || exit 1
WORK=$(cd "$WORK" && pwd -P) || exit 1
trap 'rm -r "$WORK"' EXIT

STATE="$WORK/state"
FAKE="$WORK/fakebin"
REPO="$WORK/repo"
HA="$WORK/holderA"
HB="$WORK/holderB"
HC="$WORK/holderC"
XLOG="$WORK/xcrun.log"
ILOG="$WORK/idb.log"
DEVICES="$WORK/devices"
LEASE="$STATE/ios-sim.lease"
LOCK="$STATE/ios-sim.lock"
QUEUE="$STATE/ios-sim.queue"
LOG="$STATE/sim-usage.tsv"
DT_UDID=11111111-1111-1111-1111-111111111111
P17_UDID=22222222-2222-2222-2222-222222222222
mkdir -p "$STATE" "$FAKE" "$REPO/bin" "$HA" "$HB" "$HC" "$WORK/home/bin" "$WORK/Fake.app"
# The old copy takes the folder four up from its own as its tree, so it gets one here.
OLD_SIM="$WORK/oldtree/a/b/c/d/sim.sh"
if [ -n "${OLD_SIM_SH:-}" ]; then mkdir -p "$(dirname "$OLD_SIM")"; cp "$OLD_SIM_SH" "$OLD_SIM"; fi
cp "$ROOT/bin/sim" "$REPO/bin/sim"
cp -R "$ROOT/ios" "$REPO/ios"
ln -s "$REPO/bin/sim" "$WORK/home/bin/sim"
SIM="$WORK/home/bin/sim"

# --- Fakes ----------------------------------------------------------------------------
cat > "$FAKE/xcrun" <<STUB
#!/bin/bash
echo "xcrun \$*" >> "$XLOG"
[ "\$1" = simctl ] || exit 1
shift
case "\$1" in
  list) cat "$DEVICES" ;;
  io) cp "$WORK/tiny.png" "\$4" ;;
  openurl) exit "\${FAKE_OPENURL_EXIT:-0}" ;;
  boot) sed -i '' "s/(\$2) (Shutdown)/(\$2) (Booted)/" "$DEVICES" ;;
  shutdown) sed -i '' "s/(\$2) (Booted)/(\$2) (Shutdown)/" "$DEVICES" ;;
  bootstatus | help) ;;
  # Safari that is not running makes the real one exit non-zero.
  terminate) sleep "\${FAKE_TERMINATE_SLEEP:-0}"; exit "\${FAKE_TERMINATE_EXIT:-0}" ;;
  spawn) cat "$WORK/print-disabled" 2>/dev/null ;;
  ui) [ \$# -gt 3 ] || echo "fake \$3"; exit "\${FAKE_UI_EXIT:-0}" ;;
  *) exit 1 ;;
esac
STUB
printf '#!/bin/bash\necho "idb $*" >> "%s"\n' "$ILOG" > "$FAKE/idb"
printf '#!/bin/bash\necho "pkill $*" >> "%s"\nexit 1\n' "$XLOG" > "$FAKE/pkill"
chmod +x "$FAKE/xcrun" "$FAKE/idb" "$FAKE/pkill"
[ -z "$REAL_PY" ] || ln -s "$REAL_PY" "$FAKE/python3"
[ -z "$REAL_TIMEOUT" ] || ln -s "$REAL_TIMEOUT" "$FAKE/timeout"

devices() { # devices FIRST_STATE P17_STATE
  printf '== Devices ==\n-- iOS 27.0 --\n    device-tools (%s) (%s)\n    iPhone 17 (%s) (%s)\n' \
    "$DT_UDID" "$1" "$P17_UDID" "$2" > "$DEVICES"
}
devices Booted Shutdown

# A portrait image exposes longest-edge vs width scaling errors.
"$FAKE/python3" - "$WORK/tiny.png" <<'PY'
import struct, sys, zlib
def chunk(t, d):
    return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
raw = b"".join(b"\x00" + b"\xff\x00\x00" * 100 for _ in range(200))
png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 100, 200, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
open(sys.argv[1], "wb").write(png)
PY

# Stand-in scripts in the copy. app_launcher.py exits with FAKE_INSTALL.
cat > "$REPO/ios/scripts/echo_args.py" <<'PY'
import os, sys
print("args:", " ".join(sys.argv[1:]))
print("udid:", os.environ.get("SIM_UDID", "none"))
print("art:", os.environ.get("SIM_ARTIFACT_DIR", "none"))
print("cwd:", os.getcwd())
PY
cat > "$REPO/ios/scripts/app_launcher.py" <<'PY'
import os, sys
print("install:", " ".join(sys.argv[1:]), "udid:", os.environ.get("SIM_UDID", "none"))
sys.exit(int(os.environ.get("FAKE_INSTALL", "0")))
PY
printf 'sleep "${SLEEP_SECONDS:-8}"\n' > "$REPO/ios/scripts/sleep.sh"

# Every call: no login PATH, a fake home, the temporary state, nothing inherited.
unset SIM_CONFIG SIM_HOLDER SIM_DEVICE JV_SIM_DEVICE SIM_UDID SIM_TIMEOUT CLAUDE_CODE_SESSION_ID JV_SIM_STATE_DIR
export SIM_STATE_DIR="$STATE" SIM_PATH_PREFIX="$FAKE" HOME="$WORK/home"
export PATH="$FAKE:/usr/bin:/bin:/usr/sbin:/sbin"

a() { SIM_HOLDER="$HA" "$SIM" "$@"; }
b() { SIM_HOLDER="$HB" "$SIM" "$@"; }
c() { SIM_HOLDER="$HC" "$SIM" "$@"; }

passed=0
failed=0
pass() { passed=$((passed + 1)); echo "PASS  $1"; }
fail() { failed=$((failed + 1)); echo "FAIL  $1"; }
skip() { echo "SKIP  $1"; }
# ok NAME CONDITION...: a case that is a plain test.
ok() { local name=$1; shift; if "$@"; then pass "$name"; else fail "$name"; fi; }
none() { ! "$@"; }

# check NAME WANT_EXIT EXPECT COMMAND...
check() {
  local name=$1 want=$2 expect=$3 out status=0
  shift 3
  out=$("$@" 2>&1) || status=$?
  if [ "$status" -eq "$want" ] && { [ -z "$expect" ] || grep -Eq -- "$expect" <<<"$out"; }; then
    pass "$name"
  else
    fail "$name (exit $status, wanted $want)"
    printf '%s\n' "$out" | sed 's/^/      /'
  fi
}

expires() { sed -n 's/^expires=//p' "$LEASE"; }
field() { sed -n "s/^$1=//p" "$LEASE"; }
last_log() { tail -1 "$LOG" | cut -f"$1"; }
# well_formed [FILE]: every log line has the ten fields that readers take by position,
# with numbers and an outcome where they belong. More fields at the end are fine.
well_formed() {
  awk -F '\t' 'NF < 10 || $2 !~ /^[0-9]+$/ || $8 !~ /^[0-9]+$/ ||
    $9 !~ /^(ok|fail|timeout|lock-busy|lease-refused|kept|usage|expired)$/ { bad = 1 }
    END { exit bad }' "$@"
}
now() { date +%s; }

# --- Helpers ----------------------------------------------------------------------------
check_size() {
  local png
  png=$(a screenshot "$1")
  ok "$1 screenshot is $2 by $3" [ "$(sips -g pixelWidth -g pixelHeight "$png" |
    awk '/pixelWidth:/ {w=$2} /pixelHeight:/ {print w,$2}')" = "$2 $3" ]
}
overrides() { # prints "<disabled> <enabled>"
  /usr/bin/python3 -c 'import plistlib, sys
v = list(plistlib.load(open(sys.argv[1], "rb")).values()); print(v.count(True), v.count(False))' "$OVERRIDES"
}
health() { env PATH="$1:/usr/bin:/bin" bash "$ROOT/ios/scripts/sim_health_check.sh" "${@:2}" 2>&1; }
as() { local s=$1; shift; CLAUDE_CODE_SESSION_ID=$s "$@"; }
auto_lease() { # auto_lease HOLDER SESSION: the lease `install` writes
  printf 'tree=%s\nexpires=%s\nkind=auto\nreason=installed a build\nsession=%s\n' \
    "$1" "$(($(now) + 600))" "$2" > "$LEASE"
}
# ticket HOLDER MINUTES_AGO [AGE]: a ticket as a waiter writes it, last refreshed AGE
# seconds ago (default 0).
ticket() {
  mkdir -p "$QUEUE"
  T="$QUEUE/$((($(now) - $2 * 60) * 1000))-99999"
  printf 'tree=%s\nsession=s9\nminutes=20\nreason=log check\n' "$1" > "$T"
  touch -t "$(date -r "$(($(now) - ${3:-0}))" +%Y%m%d%H%M.%S)" "$T"
}
no_tickets() { rm -rf "$QUEUE"; }
# wait_bg HOLDER NAME [SIM]: a waiter in the background, its output in $WORK/NAME.out.
# Returns when it has joined the line. $! is its own pid.
wait_bg() {
  SIM_HOLDER="$1" "${3:-$SIM}" claim --wait 20 "$2" > "$WORK/$2.out" 2>&1 &
  W=$!
  within 10 grep -q . "$WORK/$2.out"
}
within() { # within SECONDS COMMAND...: true as soon as COMMAND is
  local end=$((SECONDS + $1)); shift
  until "$@"; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 0.1; done
}
gone() { ! kill -0 "$1" 2>/dev/null; }
# The waiter's exit status. One that never ends is killed, so it fails its case.
finish() { within 20 gone "$1" || kill -9 "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
said() { grep -q "$2" "$WORK/$1.out"; }
age() { touch -t 202001010000 "$QUEUE"/*-"$1"; }
tickets() { ls "$QUEUE" | wc -l | tr -d ' '; }
# a holds it. The caller is gone: head reads the first line, then closes the pipe.
wait_gone() {
  rm -f "$WORK/gone.out"
  (SIM_HOLDER="$HB" "$SIM" claim --wait 20 "gone" 2>/dev/null | head -1 > "$WORK/gone.out") &
  W=$!
  within 10 grep -qs Queued "$WORK/gone.out"
}
# held HOLDER SECONDS_AGO KIND REASON [LINE...]: a lease with 30 minutes left.
held() {
  printf 'tree=%s\nexpires=%s\nkind=%s\nreason=%s\nsession=s1\nsince=%s\n' \
    "$1" "$(($(now) + 1800))" "$3" "$4" "$(($(now) - $2))" > "$LEASE"
  shift 4
  [ $# -eq 0 ] || printf '%s\n' "$@" >> "$LEASE"
}
left() { echo $(($(expires) - $(now))); }
# Real waiters, all at once, each on a state folder of its own.
handover() { # handover NAME WARNING HELD_SECONDS REASON [LINE...]
  local s="$WORK/ho-$1" name=$1 warn=$2
  shift 2
  mkdir -p "$s"
  LEASE="$s/ios-sim.lease" held "$HA" "$@"
  SIM_STATE_DIR="$s" SIM_HOLDER="$HB" SIM_HANDOVER_WARNING=$warn "$SIM" claim --wait 20 "$name" > "$WORK/ho-$name.out" 2>&1 &
}
in_ho() { sed -n "s/^$2=//p" "$WORK/ho-$1/ios-sim.lease"; }
# A script with no list of its own, such as a project's, logs option names only.
logged() { # logged EXPECTED ARGS...: what a run of echo_args.py with ARGS puts in the log
  local want="$1"; shift
  a run echo_args.py "$@" >/dev/null 2>&1
  [ "$(last_log 10)" = "$want" ]
}
p() { SIM_PROJECT_SCRIPTS="$PROJ" a "$@"; }
xcount() { grep -c $'\tlease-expired\t' "$LOG"; }
row() { # row AGO HOLDER COMMAND SCRIPT STATUS MS ARGS LEASE
  printf 't\t%s\t%s\t-\t%s\t%s\t%s\t%s\tok\t%s\t-\t-\t%s\t-\t-\n' "$((n - $1))" "$2" "$3" "$4" "$5" "$6" "$7" "$8" >> "$ST/sim-usage.tsv"
}
says() { ok "$1" grep -Eq "$2" <<<"$line"; }
stopped() { grep -qx "$SAFARI_STOP" "$XLOG"; }
# A lease that runs out with no release.
expired_lease() { # expired_lease HOLDER SESSION
  printf 'tree=%s\nexpires=%s\nkind=auto\nreason=opened a URL\nsession=%s\nsince=%s\n' \
    "$1" "$(($(now) - 5))" "$2" "$(($(now) - 605))" > "$LEASE"
}
stops() { grep -cx "$SAFARI_STOP" "$XLOG"; }

if [ "$PART" = calls ]; then
# --- The basics -------------------------------------------------------------------------
check "free at the start" 0 "^free$" a who
check "no command prints the usage" 2 "usage: sim <command>" a
check "an unknown command is a usage error" 2 "usage: sim <command>" a frobnicate
check "the link finds ios/scripts" 0 "^args: hello$" a run echo_args.py hello
if "$FAKE/python3" -c 'import sys; sys.exit(sys.version_info < (3, 10))' 2>/dev/null; then
  check "a copied script runs" 0 "usage" a run navigator.py --help
else
  skip "a copied script runs (python3 is older than 3.10)"
fi
check "SIM_HOLDER must be a directory" 2 "not a directory" env SIM_HOLDER="$WORK/nope" "$SIM" who

# --- The lock ---------------------------------------------------------------------------
mkdir "$LOCK"
echo "someone@mac pid=1 tree=other" > "$LOCK/owner"
check "a held lock stops a call" 1 "running another call \(holder: someone@mac" a screenshot
ok "  logged as lock-busy" [ "$(last_log 9)" = lock-busy ]
check "a held lock stops a claim" 1 "running another call" a claim 5 "under a held lock"
check "  and claims nothing" 0 "^free$" a who
ok "  a refused call leaves the lock" [ -d "$LOCK" ]
rm -r "$LOCK"
a who >/dev/null
check "the lock owner file names the holder" 0 "tree=holderA" sh -c "
  mkdir '$WORK/ownercheck' && SLEEP_SECONDS=2 SIM_HOLDER='$HA' SIM_STATE_DIR='$WORK/ownercheck' '$SIM' run sleep.sh >/dev/null 2>&1 &
  sleep 1; cat '$WORK/ownercheck/ios-sim.lock/owner'; wait"

# --- Claim, extend, release -------------------------------------------------------------
check "claim needs a reason" 2 "usage" a claim 5
check "claim needs minutes in range" 2 "usage" a claim 999 "too long"
check "claim" 0 "^Claimed: $HA \(midnight check\)" a claim 30 "midnight check"
ok "  the lease file has the six fields" [ "$(cut -d= -f1 "$LEASE" | tr '\n' ' ')" = "tree expires kind reason session since " ]
check "who names the holder" 0 "held by $HA \(midnight check\).*30 min left" a who
check "another holder sees it" 0 "held by $HA" b who

: > "$XLOG"
check "boot is refused" 3 "another worktree holds the simulator" b boot
check "boot --restart is refused" 3 "another worktree" b boot --restart
check "run is refused" 3 "midnight check" b run echo_args.py
check "screenshot is refused" 3 "another worktree" b screenshot
check "openurl is refused" 3 "another worktree" b openurl https://example.com
check "install is refused" 3 "another worktree" b install "$WORK/Fake.app"
check "claim is refused" 3 "another worktree" b claim 5 "mine now"
check "release is refused" 3 "another worktree" b release
ok "  no refused call reached xcrun or pkill" [ ! -s "$XLOG" ]
ok "  logged as lease-refused" [ "$(last_log 9)" = lease-refused ]
check "the lease survived" 0 "held by $HA \(midnight check\)" a who

check "the holder's call passes" 0 "^args: x$" a run echo_args.py x
before=$(expires)
check "a second claim extends" 0 "^Extended: " a claim 60 "longer"
ok "  to a later expiry" [ "$(expires)" -gt "$before" ]
before=$(expires)
check "a shorter claim does not shorten" 0 "^Extended: " a claim 1 "shorter"
ok "  the expiry is unchanged" [ "$(expires)" -eq "$before" ]
check "release" 0 "^Released" a release
check "free after release" 0 "^free$" b who
check "release with no lease" 0 "No lease" a release
check "no lease, no refusal" 0 "^args: " b run echo_args.py
check "a plain call claims nothing" 0 "^free$" a who

# --- Renewal and expiry -----------------------------------------------------------------
printf 'tree=%s\nexpires=%s\nkind=auto\nreason=installed a build\nsession=s1\n' "$HA" "$(($(now) + 30))" > "$LEASE"
a run echo_args.py >/dev/null 2>&1
ok "the holder's call renews its lease" [ "$(expires)" -gt "$(($(now) + 500))" ]
ok "  and keeps its kind, reason and session" [ "$(field kind)/$(field reason)/$(field session)" = "auto/installed a build/s1" ]

printf 'tree=%s\nexpires=1\nkind=claim\nreason=old\n' "$HA" > "$LEASE"
check "an expired lease is ignored" 0 "^free$" b who
check "  and can be claimed over" 0 "^Claimed: $HB" b claim 5 "after expiry"
check "  now the first holder is refused" 3 "after expiry" a screenshot
b release >/dev/null
mkdir "$WORK/gone"
SIM_HOLDER="$WORK/gone" "$SIM" claim 5 "soon gone" >/dev/null
rm -r "$WORK/gone"
check "a lease whose holder folder was removed is ignored" 0 "^free$" a who
check "  and another holder can claim" 0 "^Claimed: " a claim 5 "after gone"
a release >/dev/null
printf 'tree=%s\nexpires=$(touch %s)\n' "$HA" "$WORK/sourced" > "$LEASE"
check "a malformed lease is ignored" 0 "^free$" a who
ok "  and never executed" [ ! -e "$WORK/sourced" ]
rm -f "$LEASE"

# --- Holder identity --------------------------------------------------------------------
if git --version >/dev/null 2>&1; then
  git init -q "$WORK/gitrepo" && mkdir -p "$WORK/gitrepo/sub/deeper"
  check "the default holder is the git top level" 0 "^Claimed: $WORK/gitrepo \(" \
    sh -c "cd '$WORK/gitrepo/sub/deeper' && '$SIM' claim 5 'from a subfolder'"
  check "  so a call from its root is the same holder" 0 "^claim " sh -c "cd '$WORK/gitrepo' && '$SIM' who --raw"
  (cd "$WORK/gitrepo" && "$SIM" release >/dev/null)
else
  skip "the default holder is the git top level (no git)"
fi
mkdir -p "$WORK/plain"
if ! (cd "$WORK/plain" && git rev-parse --show-toplevel >/dev/null 2>&1); then
  check "outside git, the holder is the working folder" 0 "^Claimed: $WORK/plain \(" \
    sh -c "cd '$WORK/plain' && '$SIM' claim 5 'plain'"
  (cd "$WORK/plain" && "$SIM" release >/dev/null)
else
  skip "outside git, the holder is the working folder (the temp folder is inside a repo)"
fi
ln -s "$HA" "$WORK/linkA"
check "SIM_HOLDER through a link is the physical path" 0 "^Claimed: $HA \(" env SIM_HOLDER="$WORK/linkA" "$SIM" claim 5 "via link"
a release >/dev/null

# --- Devices ----------------------------------------------------------------------------
: > "$XLOG"
out=$(a screenshot full 2>&1)
ok "screenshot prints a PNG under the holder" grep -Eq "^$HA/\.sim-artifacts/shot-[0-9-]+/screenshot\.png$" <<<"$out"
ok "  uses the resolved udid" grep -q "^xcrun simctl io $DT_UDID screenshot " "$XLOG"
ok "  never booted" none grep -q booted "$XLOG"
check_size full 100 200
check_size half 50 100
check_size quarter 25 50
check_size thumb 12 24
sips -r 90 "$WORK/tiny.png" >/dev/null
check_size half 100 50
check "screenshot takes no other size" 2 "usage" a screenshot huge
ok "  logged as usage" [ "$(last_log 9)" = usage ]

devices Shutdown Booted
check "another booted device is refused" 1 "another simulator is booted" a screenshot full
: > "$XLOG"
check "SIM_DEVICE by name picks it" 0 "screenshot.png" env SIM_DEVICE="iPhone 17" SIM_HOLDER="$HA" "$SIM" screenshot full
ok "  with its udid" grep -q "simctl io $P17_UDID screenshot" "$XLOG"
check "JV_SIM_DEVICE works too" 0 "screenshot.png" env JV_SIM_DEVICE="iPhone 17" SIM_HOLDER="$HA" "$SIM" screenshot full
check "SIM_DEVICE by udid" 0 "screenshot.png" env SIM_DEVICE="$P17_UDID" SIM_HOLDER="$HA" "$SIM" screenshot full
check "SIM_DEVICE wins over JV_SIM_DEVICE" 1 "no device named \"nope\"" \
  env SIM_DEVICE=nope JV_SIM_DEVICE="iPhone 17" SIM_HOLDER="$HA" "$SIM" screenshot full
printf '== Devices ==\n-- iOS 27.0 --\n    iPhone 17 (%s) (Booted)\n' "$P17_UDID" > "$DEVICES"
: > "$XLOG"
check "with no device-tools, the one booted device" 0 "screenshot.png" a screenshot full
ok "  with its udid" grep -q "simctl io $P17_UDID screenshot" "$XLOG"
check "a named device that does not exist" 1 "no device named \"nope\"" env SIM_DEVICE=nope SIM_HOLDER="$HA" "$SIM" screenshot full
devices Booted Shutdown

check "run exports the resolved udid" 0 "^udid: $DT_UDID$" a run echo_args.py
check "run expands {art}" 0 "^args: $HA/\.sim-artifacts/run-[0-9-]+/x\.png$" a run echo_args.py '{art}/x.png'
check "  and sets SIM_ARTIFACT_DIR" 0 "^art: $HA/\.sim-artifacts/run-" a run echo_args.py
check "  and runs in the holder folder" 0 "^cwd: $HA$" a run echo_args.py
devices Booted Booted
check "run with an unresolved device exports none" 0 "^udid: none$" a run echo_args.py
devices Booted Shutdown

# --- run: script names ------------------------------------------------------------------
check "run needs a script" 2 "usage" a run
check "run refuses a path" 2 "not a script name" a run ../bin/sim
check "run refuses a subfolder" 2 "not a script name" a run common/device_utils.py
check "run refuses .." 2 "not a script name" a run ..
check "run refuses a missing script" 2 "no such script" a run nope.py
ok "  logged as usage" [ "$(last_log 9)" = usage ]
check "run refuses a folder" 2 "no such script" a run common

# --- openurl ----------------------------------------------------------------------------
for bad in example.com "javascript:alert(1)" "1http://x" "-x://y" "://x" "" "http:/x"; do
  check "openurl refuses '$bad'" 2 "usage: sim openurl" a openurl "$bad"
done
check "openurl takes one URL" 2 "usage" a openurl https://a https://b
ok "  a refused URL takes no lease" [ "$(a who)" = free ]
: > "$XLOG"
check "openurl on a free device" 0 "^Opened: https://example.com/x\?y=1$" a openurl "https://example.com/x?y=1"
ok "  opens it on the resolved udid" grep -qx "xcrun simctl openurl $DT_UDID https://example.com/x?y=1" "$XLOG"
ok "  never booted" none grep -q booted "$XLOG"
ok "URL omitted from log" [ "$(last_log 10)" = "[redacted]" ]
ok "  logged as openurl" [ "$(last_log 5)/$(last_log 9)" = "openurl/ok" ]
check "  and takes the 10-minute lease" 0 "^auto [0-9]+ - opened a URL$" a who --raw
ok "  of 10 minutes" [ "$(expires)" -ge "$(($(now) + 590))" ]
check "a custom scheme" 0 "^Opened: " a openurl "myapp+dev.x-y://path"
check "http" 0 "^Opened: " a openurl "http://192.168.1.5:5173/"
a release >/dev/null
check "a failed openurl on a free device" 1 "could not open" env FAKE_OPENURL_EXIT=5 SIM_HOLDER="$HA" "$SIM" openurl https://example.com
check "  gives the lease back" 0 "^free$" a who
a openurl https://example.com >/dev/null
check "a failed openurl over its own lease" 1 "" env FAKE_OPENURL_EXIT=5 SIM_HOLDER="$HA" "$SIM" openurl https://example.com
check "  keeps it" 0 "held by $HA \(opened a URL\)" a who
a release >/dev/null
a claim 5 "my check" >/dev/null
check "a failed openurl under a claim" 1 "" env FAKE_OPENURL_EXIT=5 SIM_HOLDER="$HA" "$SIM" openurl https://example.com
check "  keeps the claim" 0 "held by $HA \(my check\)" a who
a release >/dev/null
devices Booted Booted
check "an openurl with no device to resolve" 1 "another simulator is booted" a openurl https://example.com
check "  gives the lease back" 0 "^free$" a who
devices Booted Shutdown

# --- install ----------------------------------------------------------------------------
check "install needs an app folder" 2 "usage: sim install" a install "$WORK/nope.app"
check "a failed install on a free device" 1 "" env FAKE_INSTALL=1 SIM_HOLDER="$HA" "$SIM" install "$WORK/Fake.app"
check "  leaves it free" 0 "^free$" a who
check "an install takes a lease" 0 "^install: --install $WORK/Fake.app udid: $DT_UDID$" a install "$WORK/Fake.app"
ok "  logged as install app_launcher.py" [ "$(last_log 5) $(last_log 6)" = "install app_launcher.py" ]
check "  and keeps it" 0 "held by $HA \(installed a build\)" a who
check "a failed install over its own lease" 1 "" env FAKE_INSTALL=1 SIM_HOLDER="$HA" "$SIM" install "$WORK/Fake.app"
check "  keeps that lease" 0 "held by $HA \(installed a build\)" a who
a release >/dev/null
a claim 5 "a check" >/dev/null
check "a failed install under a claim" 1 "" env FAKE_INSTALL=1 SIM_HOLDER="$HA" "$SIM" install "$WORK/Fake.app"
check "  keeps the claim" 0 "held by $HA \(a check\)" a who
a release >/dev/null

# --- boot -------------------------------------------------------------------------------
devices Shutdown Shutdown
: > "$XLOG"; : > "$ILOG"
check "boot from shut down" 0 "^Booted: device-tools \($DT_UDID\)" a boot
ok "  boots the resolved udid" grep -qx "xcrun simctl boot $DT_UDID" "$XLOG"
ok "  waits for it" grep -qx "xcrun simctl bootstatus $DT_UDID -b" "$XLOG"
ok "  retires the companion" grep -q "^pkill -x idb_companion" "$XLOG"
ok "  and connects a new one" grep -qx "idb connect $DT_UDID" "$ILOG"
: > "$XLOG"; : > "$ILOG"
check "boot when booted" 0 "^Booted: " a boot
ok "  does not boot again" none grep -q "simctl boot " "$XLOG"
ok "  nor connect" [ ! -s "$ILOG" ]
ok "  and lists the devices once" [ "$(grep -c 'simctl list' "$XLOG")" = 1 ]
: > "$XLOG"
check "boot --restart" 0 "^Booted: " a boot --restart
ok "  shuts down, then boots" [ "$(grep -E 'simctl (shutdown|boot) ' "$XLOG" | tr '\n' '|')" = "xcrun simctl shutdown $DT_UDID|xcrun simctl boot $DT_UDID|" ]
check "boot takes no other flag" 2 "usage: sim boot" a boot --now

# With no config, every iOS service stays on.
ok "a boot with no config turns no service off" [ ! -e "$STATE/com.apple.CoreSimulator.SimDevice.$DT_UDID" ]

# The disabled services, as a device reads them when it boots.
echo ios_disabled_services=on > "$WORK/services-config"
export SIM_CONFIG="$WORK/services-config"
OVERRIDES="$STATE/com.apple.CoreSimulator.SimDevice.$DT_UDID/disabled.plist"
LISTED=$(grep -c '^com\.apple\.' "$ROOT/ios/disabled-services")
rm -rf "$(dirname "$OVERRIDES")"
devices Shutdown Shutdown
check "a cold boot with no overrides folder" 0 "^Booted: " a boot
ok "  disables every listed service" [ "$(overrides)" = "$LISTED 0" ]
ok "  in a folder only this user can read" [ "$(stat -f %Lp "$(dirname "$OVERRIDES")")" = 700 ]
/usr/bin/python3 -c 'import plistlib, sys
plistlib.dump({"com.apple.nanonewscd": False, "com.apple.dropped": True}, open(sys.argv[1], "wb"))' "$OVERRIDES"
: > "$XLOG"
check "a warm boot" 0 "^Booted: " a boot
ok "  leaves the file alone" [ "$(overrides)" = "1 1" ]
ok "  and does not ask the device" none grep -q "simctl spawn" "$XLOG"
a boot --restart >/dev/null 2>&1
ok "a restart keeps launchd's own entries and drops one no longer listed" [ "$(overrides)" = "$LISTED 1" ]
check "boot --restart --all-services" 0 "^Booted: " a boot --restart --all-services
ok "  turns them all on" [ "$(overrides)" = "0 1" ]
check "--all-services alone" 2 "usage: sim boot" a boot --all-services
devices Shutdown Shutdown
a boot >/dev/null 2>&1
ok "the next cold boot turns them off again" [ "$(overrides)" = "$LISTED 1" ]
echo '"com.apple.PosterBoard" => enabled' > "$WORK/print-disabled"
check "a device that ignores the list still boots, with a note" 0 "NOTE: iOS ignored" a boot --restart
echo '"com.apple.PosterBoard" => disabled' > "$WORK/print-disabled"
ok "one that took it gets no note" none grep -q NOTE <<<"$(a boot --restart 2>&1)"
echo "not a plist" > "$OVERRIDES"
check "a file it cannot read: still boots, with a note" 0 "NOTE: could not write" a boot --restart
rm -rf "$(dirname "$OVERRIDES")"
devices Shutdown Shutdown
check "a cold boot prints the device without its old state" 0 "^Booted: device-tools \($DT_UDID\)$" a boot
# A list of the user's own, then none again.
printf '# mine\ncom.apple.mine\n' > "$WORK/my-services"
echo "ios_disabled_services=$WORK/my-services" > "$SIM_CONFIG"
a boot --restart >/dev/null 2>&1
ok "ios_disabled_services can name another list" [ "$(overrides | cut -d' ' -f1)" = 1 ]
echo '"com.apple.mine" => disabled' > "$WORK/print-disabled"
ok "  whose own service says that the device took it" none grep -q NOTE <<<"$(a boot --restart 2>&1)"
echo '"com.apple.PosterBoard" => disabled' > "$WORK/print-disabled"
check "  or did not" 0 "NOTE: iOS ignored" a boot --restart
echo ios_disabled_services=off > "$SIM_CONFIG"
a boot --restart >/dev/null 2>&1
ok "  off leaves what an earlier list wrote" [ "$(overrides | cut -d' ' -f1)" = 1 ]
a boot --restart --all-services >/dev/null 2>&1
ok "  until --all-services clears it" [ "$(overrides | cut -d' ' -f1)" = 0 ]
unset SIM_CONFIG
rm -rf "$(dirname "$OVERRIDES")"

# --- The config file ----------------------------------------------------------------------
CONF="$WORK/conf"
conf() { printf '%s\n' "$@" > "$CONF"; }                     # the file, one line for each argument
real() { env -u SIM_STATE_DIR SIM_HOLDER="$HA" "$SIM" "$@"; }  # no test state folder: $HOME is fake
with() { SIM_CONFIG="$CONF" "$@"; }
DEF="$HOME/.local/state/device-tools"
check "with no config, a claim" 0 "^Claimed" real claim 5 "defaults"
ok "  keeps its lease in the default folder" [ -f "$DEF/ios-sim.lease" ]
ok "  which only this user can open" [ "$(stat -f %Lp "$DEF")" = 700 ]
ok "  and logs to ~/Library/Logs/device-tools" [ -s "$HOME/Library/Logs/device-tools/sim-usage.tsv" ]
chmod 755 "$DEF"; real who >/dev/null
ok "  a folder that was opened up is closed again" [ "$(stat -f %Lp "$DEF")" = 700 ]
real release >/dev/null
rm -rf "$DEF"; ln -s "$WORK" "$DEF"
check "  a link in its place is refused" 1 "not a folder of yours" real who
rm "$DEF"
mkdir -p "$WORK/st"
conf "# a comment" "ios_state_dir=$WORK/st" ios_state_name=other-name "ios_usage_log=$WORK/logs/u.tsv" "android_host=x"
check "the config moves the state" 0 "^Claimed" with real claim 5 "moved"
ok "  to its folder and name" [ -f "$WORK/st/other-name.lease" ]
ok "  and the log" grep -q "5 moved" "$WORK/logs/u.tsv"
ok "  and makes no default folder" [ ! -e "$DEF" ]
with real release >/dev/null
check "SIM_STATE_DIR wins over its folder" 0 "^Claimed" with a claim 5 "env"
ok "  and keeps its name" [ -f "$STATE/other-name.lease" ]
with a release >/dev/null
mkdir -p "$HOME/.config/device-tools"
echo ios_state_name=from-home > "$HOME/.config/device-tools/config"
a claim 5 "home" >/dev/null
ok "the file in ~/.config/device-tools is read" [ -f "$STATE/from-home.lease" ]
a release >/dev/null; rm "$HOME/.config/device-tools/config"
devices Booted Shutdown
conf "ios_device=iPhone 17"
check "ios_device picks the device" 1 "another simulator is booted" with a screenshot full
devices Shutdown Booted
check "  by its name" 0 "screenshot.png" with a screenshot full
check "  and SIM_DEVICE wins over it" 1 "no device named \"nope\"" env SIM_CONFIG="$CONF" SIM_DEVICE=nope SIM_HOLDER="$HA" "$SIM" screenshot full
printf 'ios_device=iPhone 17' > "$CONF"
check "  a last line with no line break counts" 0 "screenshot.png" with a screenshot full
devices Booted Shutdown
conf "ios_device=\$(touch $WORK/ran)"
with a screenshot full >/dev/null 2>&1 || true
ok "nothing in the config is run" [ ! -e "$WORK/ran" ]
printf 'ios_device=iPhone 17\r\n\r\n' > "$CONF"; devices Shutdown Booted
check "Windows line ends are fine" 0 "screenshot.png" with a screenshot full
devices Booted Shutdown
conf "  ios_state_name=foo"
check "a key with a space before it is refused" 2 "unknown key" with a who
conf "ios_state_name = foo"
check "  or after it" 2 "unknown key" with a who
conf "ios_state_name"
check "a key with no value is refused" 2 "unknown key" with a who
conf "state_name=foo"
check "a key of neither half is refused" 2 "unknown key" with a who
conf "ios_state_dir=$WORK/not-there"
check "a state folder that is not there is refused" 2 "not a folder" with a who
ln -s "$WORK/nowhere" "$HOME/.config/device-tools/config"
check "a config that is a dangling link is refused" 2 "cannot read the config" a who
rm "$HOME/.config/device-tools/config"; chmod 000 "$HOME/.config/device-tools"
check "  and one in a folder that cannot be searched" 2 "cannot read the config" a who
chmod 755 "$HOME/.config/device-tools"
conf "ios_devise=x"
check "an unknown ios_ key is refused" 2 "unknown key in $CONF: ios_devise" with a who
conf "ios_state_dir=here"
check "a relative state folder is refused" 2 "not an absolute path" with a who
conf "ios_state_name=../x"
check "a state name with a slash is refused" 2 "not a plain name" with a who
conf "ios_disabled_services=$WORK/none"
check "a service list that is not there is refused" 2 "not on, off or a file" with a who
rm "$CONF"
check "a SIM_CONFIG that is not there is refused" 2 "cannot read the config" with a who

# --- sim_health_check.sh ----------------------------------------------------------------
printf '#!/bin/bash\necho "Xcode 0"\n' > "$FAKE/xcodebuild"
chmod +x "$FAKE/xcodebuild"
: > "$XLOG"; : > "$ILOG"
check "the health check finds the booted device" 0 "1 simulator\(s\) currently booted" a run sim_health_check.sh
ok "  lists the devices once, after the wrapper's own list" [ "$(grep -c 'simctl list' "$XLOG")" = 2 ]
ok "  and taps the resolved device" grep -qx "idb ui tap 1 1 --udid $DT_UDID" "$ILOG"
check "  and counts the iPhones" 0 "Found 1 available simulator" a run sim_health_check.sh
devices Shutdown Shutdown
check "the health check fails with no booted device" 1 "No simulator is booted" a run sim_health_check.sh
rm "$FAKE/xcodebuild"
devices Booted Shutdown

# Run directly, under a PATH with no idb, no simulators and nothing booted.
HFAKE="$WORK/healthbin"
OLDPY="$WORK/oldpy"
mkdir -p "$HFAKE" "$OLDPY"
printf '#!/bin/bash\ncase "$*" in "simctl help") ;; "simctl list devices"*) echo "== Devices ==" ;; *) exit 1 ;; esac\n' > "$HFAKE/xcrun"
printf '#!/bin/bash\necho /Applications/Xcode.app/Contents/Developer\n' > "$HFAKE/xcode-select"
printf '#!/bin/bash\necho "Xcode 0"\n' > "$HFAKE/xcodebuild"
# An old python3: a version for platform, a failure for the version test.
printf '#!/bin/sh\ncase "$*" in *platform*) echo 3.8.18 ;; *) exit 1 ;; esac\n' > "$OLDPY/python3"
chmod +x "$HFAKE"/* "$OLDPY/python3"
[ -z "$REAL_PY" ] || ln -s "$REAL_PY" "$HFAKE/python3"
check "check-idb fails without idb" 1 "IDB not found" health "$HFAKE" --check-idb
out=$(health "$HFAKE") && status=0 || status=$?
ok "the health check fails without idb" [ "$status" = 1 ]
ok "  nothing booted gives no integer error" none grep -q "integer expression" <<<"$out"
ok "  and accepts this Python" grep -q "Python 3 is installed" <<<"$out"
check "the health check rejects Python 3.8" 1 "Python 3\.8\.18 is too old" health "$OLDPY:$HFAKE"

# --- The selected Xcode -----------------------------------------------------------------
STAMP=$(grep -o 'COMPANION_STAMP="[^"]*"' "$SIM" | head -1 | sed 's/.*\///; s/"$//')
STAMP="$STATE/$STAMP"
BETA="$WORK/Xcode Beta.app"
mkdir -p "$BETA/Contents/Developer"
touch -t 202001020304 "$BETA"
printf '#!/bin/bash\necho "%s/Contents/Developer"\n' "$BETA" > "$FAKE/xcode-select"
chmod +x "$FAKE/xcode-select"
rm -f "$STAMP"; : > "$XLOG"
a run echo_args.py >/dev/null 2>&1
ok "a renamed selected Xcode supplies the companion stamp" [ "$(cat "$STAMP")" = "$(/usr/bin/stat -f %m "$BETA")" ]
ok "  a changed stamp retires the companion by its exact name" grep -qx "pkill -x idb_companion" "$XLOG"
: > "$XLOG"
a run echo_args.py >/dev/null 2>&1
ok "  an unchanged Xcode keeps it" none grep -q pkill "$XLOG"
printf '#!/bin/bash\necho /Library/Developer/CommandLineTools\n' > "$FAKE/xcode-select"
a run echo_args.py >/dev/null 2>&1
ok "the command line tools fall back to /Applications/Xcode.app" \
  [ "$(cat "$STAMP")" = "$(/usr/bin/stat -f %m /Applications/Xcode.app 2>/dev/null || echo 0)" ]
rm -f "$FAKE/xcode-select"

# --- crop.py ----------------------------------------------------------------------------
check "crop writes to the run's artifact folder" 0 "-> $HA/\.sim-artifacts/[^ ]+/sim-crop-[0-9-]+\.png" \
  a run crop.py --region "10 50" --from "$WORK/tiny.png" --scale 1
check "crop keeps an explicit output path" 0 "-> $WORK/crop-out\.png" \
  a run crop.py --region "10 50" --from "$WORK/tiny.png" --scale 1 --output "$WORK/crop-out.png"
ok "  and writes it" [ -s "$WORK/crop-out.png" ]
a release >/dev/null 2>&1

# --- release-session --------------------------------------------------------------------
check "claim records its session" 0 "^Claimed: " as s1 a claim 5 "s1 check"
ok "  session=s1" [ "$(field session)" = s1 ]
as s2 a run echo_args.py >/dev/null 2>&1
ok "a renewal from another session keeps the owner" [ "$(field session)" = s1 ]
check "release-session needs an id" 2 "usage" a release-session
check "release-session takes no id that is a flag" 2 "usage" a release-session --auto-only
check "release-session takes no other flag" 2 "usage" a release-session s1 --all
check "another session's release keeps it" 0 "^Kept: session s1" a release-session s2
check "--auto-only keeps a claim with exit 4" 4 "^Kept: this session's claim" a release-session s1 --auto-only
ok "  logged as kept" [ "$(last_log 9)" = kept ]
check "  and the claim is intact" 0 "held by $HA \(s1 check\)" a who
check "the owner's release ends it" 0 "^Released" a release-session s1
check "  free after" 0 "^free$" a who
check "a session release with no lease" 0 "No lease" a release-session s1
auto_lease "$HA" s1
check "--auto-only ends an auto lease" 0 "^Released" a release-session s1 --auto-only
as s1 b claim 5 "holder b" >/dev/null
check "another holder's lease is kept" 0 "^Kept: another worktree" as s1 a release-session s1
check "  and still held by b" 0 "held by $HB" a who
b release >/dev/null

# --- who --------------------------------------------------------------------------------
check "who --raw when free" 0 "^free$" a who --raw
check "who takes no other flag" 2 "usage: sim who" a who --what
auto_lease "$HA" s1
check "who --raw for an auto lease" 0 "^auto [0-9]+ s1 installed a build$" a who --raw
check "  another holder sees other" 0 "^other$" b who --raw
as s1 a claim 5 "a reason with spaces" >/dev/null
check "who --raw for a claim" 0 "^claim [0-9]+ s1 a reason with spaces$" a who --raw
a release >/dev/null
check "JV_SIM_STATE_DIR moves the state too" 0 "^held by $HA" sh -c "
  SIM_HOLDER='$HA' '$SIM' claim 5 'state dir' >/dev/null &&
  env -u SIM_STATE_DIR JV_SIM_STATE_DIR='$STATE' SIM_HOLDER='$HB' '$SIM' who"
a release >/dev/null

fi

if [ "$PART" = waiting ]; then
# --- Waiting for the lock ----------------------------------------------------------------
mkdir "$LOCK"
t=$SECONDS
check "release-session does not wait for a busy lock" 1 "^ERROR: the simulator is running another call" a release-session s1
ok "  it fails at once" [ $((SECONDS - t)) -lt 3 ]
(sleep 1.5; rmdir "$LOCK") &
check "a call waits for a busy lock" 0 "^args: x$" a run echo_args.py x
wait
a claim 5 "holds it" >/dev/null
mkdir "$LOCK"
t=$SECONDS
check "a refused claim never takes the lock" 3 "another worktree" b claim 5 "under a held lock"
check "  nor does a refused run" 3 "another worktree" b run echo_args.py
ok "  and neither waits for it" [ $((SECONDS - t)) -lt 4 ]
rmdir "$LOCK"
a release >/dev/null

# --- The queue: tickets -------------------------------------------------------------------

: > "$XLOG"
for call in "claim 5 mine" boot "run echo_args.py" screenshot "openurl https://example.com" "install $WORK/Fake.app"; do
  no_tickets; ticket "$HB" 3
  check "free, but b is next: ${call%% *} is refused" 3 "next in line" a $call
done
ok "  logged as lease-refused" [ "$(last_log 9)" = lease-refused ]
ok "  no refused call reached xcrun or pkill" [ ! -s "$XLOG" ]
no_tickets; ticket "$HB" 3
check "  the refusal names b" 3 "  $HB \(log check\), for 20 min, waiting [34] min" a claim 5 "mine"
check "who lists the line" 0 "^  1\. $HB \(log check\), for 20 min, waiting [34] min" a who
check "  below free" 0 "^free$" a who
check "who --raw does not" 0 "^free$" a who --raw
ok "  and prints one line" [ "$(a who --raw | wc -l)" -eq 1 ]
check "release is not refused by the line" 0 "No lease" a release
check "b itself may call" 0 "^args: x$" b run echo_args.py x
check "  and claim" 0 "^Claimed: $HB" b claim 5 "my turn"
ok "  its own ticket is not another waiter" none grep -q waiting <<<"$(b claim 5 again 2>&1)"
b release >/dev/null

no_tickets; a claim 30 "holds it" >/dev/null; ticket "$HC" 14; ticket "$HB" 2
for call in "claim 5 more" boot "run echo_args.py" screenshot "openurl https://example.com" "install $WORK/Fake.app"; do
  touch "$QUEUE"/*
  rm -f "$STATE/sim-waiting.told"
  check "the holder is told by ${call%% *}" 0 "^2 waiting, longest 1[45] min\. Release when done\.$" a $call
done
touch "$QUEUE"/*
rm -f "$STATE/sim-waiting.told"
ok "  on stderr only" none grep -q waiting <<<"$(a run echo_args.py 2>/dev/null)"
check "who --raw stays one lease line" 0 "^claim [0-9]+ - more$" a who --raw
ok "  with no line list" [ "$(a who --raw | wc -l)" -eq 1 ]
a release >/dev/null

no_tickets; ticket "$HB" 3 20
check "a ticket not refreshed for 15 s is skipped" 0 "^Claimed: $HA" a claim 5 "past it"
ok "  and keeps its place" [ -f "$T" ]
a release >/dev/null
no_tickets; ticket "$WORK/nope" 3
check "a ticket whose holder folder is gone is skipped" 0 "^args: " a run echo_args.py
no_tickets; mkdir -p "$QUEUE"; echo 'tree=$(touch '"$WORK"'/sourced)' > "$QUEUE/junk"
check "a malformed ticket is skipped" 0 "^args: " a run echo_args.py
ok "  and never executed" [ ! -e "$WORK/sourced" ]
no_tickets

# --- The queue: waiters -------------------------------------------------------------------

check "claim --wait needs a reason" 2 "usage: sim claim \[--wait\]" a claim --wait 5
check "claim --wait needs minutes in range" 2 "usage" a claim --wait 999 "x"
check "claim --wait on a free device claims at once" 0 "^Claimed: $HA \(now\).* 5 min left$" as s7 a claim --wait 5 "now"
ok "  with its session and kind" [ "$(field session)/$(field kind)" = s7/claim ]
ok "  and leaves the line" [ "$(tickets)" = 0 ]
ok "  logged as claim --wait" [ "$(last_log 5) $(last_log 6) $(last_log 9)" = "claim --wait ok" ]

wait_bg "$HB" w1; w1=$W
ok "a waiter says who it waits for" said w1 "^Queued: 1st in line. Held by holderA, at most 5 min left\.$"
wait_bg "$HC" w2; w2=$W
ok "  the next one is 2nd" said w2 "^Queued: 2nd in line. Held by holderA"
check "a waiter that has the lease extends it at once" 0 "^Extended: $HA \(longer\)" a claim --wait 30 "longer"
ok "  and keeps no ticket" [ "$(tickets)" = 2 ]
mkdir "$LOCK"; sleep 2
ok "waiting takes no lock" kill -0 "$w1" "$w2"
rmdir "$LOCK"
a release >/dev/null
check "after the release, a third holder cannot cut in" 3 "holderB" a claim 5 "cut in"
check "  nor install" 3 "holderB" a install "$WORK/Fake.app"
ok "the first waiter gets the device" within 10 said w1 "^Claimed: $HB (w1).* 20 min left$"
finish "$w1"; ok "  and exits 0" [ $? -eq 0 ]
ok "  it is told of the other" said w1 "^1 waiting, longest"
ok "  logged with the time waited" awk -F '\t' '$3 == "holderB" && $6 == "--wait" && $9 == "ok" && $8 > 2000 { f = 1 } END { exit !f }' "$LOG"
ok "  the second still waits" kill -0 "$w2"
b release >/dev/null
finish "$w2"; ok "then the second gets it" [ "$?/$(field tree)" = "0/$HC" ]
ok "  and the line is empty" [ "$(tickets)" = 0 ]

# c holds it. The first waiter is killed, so the second gets it.
wait_bg "$HA" k1; k1=$W
wait_bg "$HB" k2; k2=$W
{ kill -9 "$k1"; wait "$k1"; } 2>/dev/null
c release >/dev/null
check "a killed waiter holds its place for a moment" 3 "holderA" c claim 5 "early"
age "$k1"
finish "$k2"; ok "  then the next one claims" [ "$?/$(field tree)" = "0/$HB" ]
no_tickets

# b holds it. A stopped waiter is passed, and has its place again when it runs on.
wait_bg "$HA" s1; s1=$W
wait_bg "$HC" s2; s2=$W
kill -STOP "$s1"; age "$s1"
b release >/dev/null
finish "$s2"; ok "a stopped waiter is passed" [ "$?/$(field tree)" = "0/$HC" ]
wait_bg "$HB" s3; s3=$W
ok "  and not counted" said s3 "1st in line"
kill -CONT "$s1"; sleep 2
c release >/dev/null
finish "$s1"; ok "  it has its place again when it runs on" [ "$?/$(field tree)" = "0/$HA" ]
kill -TERM "$s3"
finish "$s3"; ok "a waiter that gets SIGTERM stops" [ $? -eq 143 ]
ok "  and leaves the line" [ "$(tickets)" = 0 ]
ok "  logged as fail" [ "$(last_log 6)/$(last_log 7)/$(last_log 9)" = "--wait/143/fail" ]

wait_gone
ok "a waiter whose caller is gone still waits" [ "$(tickets)" = 1 ]
a release >/dev/null
finish "$W"
ok "  at its turn it leaves the line" [ "$(tickets)" = 0 ]
ok "  logged as fail" [ "$(last_log 3)/$(last_log 6)/$(last_log 9)" = "holderB/--wait/fail" ]
check "  and takes no lease" 0 "^free$" a who
ok "  nor leaves the lock" [ ! -d "$LOCK" ]

a claim 5 "holds it" >/dev/null
wait_gone
auto_lease "$HB" s1
before=$(expires)
finish "$W"
ok "  nor does it extend a lease its holder has" [ "$(expires)/$(field kind)" = "$before/auto" ]
b release >/dev/null

mkdir "$WORK/leaving"
a claim 5 "holds it" >/dev/null
wait_bg "$WORK/leaving" left; left=$W
rmdir "$WORK/leaving"
finish "$left"; ok "a waiter whose holder folder is removed gives up" [ $? -eq 1 ]
ok "  and says why" said left "holder folder was removed"

# The same script with short limits.
sed -e 's/^WAIT_LIMIT=7200$/WAIT_LIMIT=3/' -e 's/^WAIT_LOCK_LIMIT=300$/WAIT_LOCK_LIMIT=2/' "$REPO/bin/sim" > "$REPO/bin/sim-short"
chmod +x "$REPO/bin/sim-short"
if [ "$(grep -Ec '^WAIT(_LOCK)?_LIMIT=[23]$' "$REPO/bin/sim-short")" -eq 2 ]; then
  check "a wait gives up at its limit" 3 "gave up after waiting" env SIM_HOLDER="$HB" "$REPO/bin/sim-short" claim --wait 5 "too long"
  ok "  and leaves the line" [ "$(tickets)" = 0 ]
  ok "  logged as lease-refused" [ "$(last_log 6)/$(last_log 9)" = "--wait/lease-refused" ]
  a release >/dev/null
  mkdir "$LOCK"
  echo "someone@mac pid=1 tree=other" > "$LOCK/owner"
  check "a waiter gives up on a lock that stays busy at its turn" 1 "running another call \(holder: someone@mac" \
    env SIM_HOLDER="$HB" "$REPO/bin/sim-short" claim --wait 5 "stale lock"
  ok "  and leaves the lock" [ -d "$LOCK" ]
  rm -r "$LOCK"
else
  fail "the short limits are set (did the names in bin/sim change?)"
fi
a release >/dev/null

fi

if [ "$PART" = handover ]; then
# --- The queue: a long lease goes to the next in line ------------------------------------
TOLD="$STATE/sim-waiting.told"
no_tickets; rm -f "$TOLD"

# Told once a minute, then on every call in the last minutes.
held "$HA" 60 claim long; ticket "$HB" 2
check "a holder others wait for hears when it ends" 0 "^Release before you edit or rebuild\. The next in line gets the simulator in 17 min at the latest\.$" a run echo_args.py
touch "$T"; ok "  and not again within the minute" none grep -Eq 'waiting|next in line' <<<"$(a run echo_args.py 2>&1)"
echo "$(($(now) - 61)) $HA" > "$TOLD"
touch "$T"; check "  but again after it" 0 "^1 waiting, longest" a run echo_args.py
touch "$T"; check "who says it too" 0 "^Goes to the next in line by [0-9:]+, because others wait\.$" c who
touch "$T"; check "  who --raw does not" 0 "^claim [0-9]+ s1 long$" a who --raw
held "$HA" 60 claim long keep=1
touch "$T"; ok "  nor who for a lease kept" none grep -q "Goes to" <<<"$(c who)"
held "$HA" 1000 claim long "yield=$(($(now) + 100))"
for i in 1 2; do
  touch "$T"; check "in its last minutes every call says so ($i)" 0 "^The simulator goes to the next in line in (100|[6-9][0-9]) s\." a run echo_args.py
done

# What a holder can still do then.
printf 'expires=%s\n' "$(($(now) + 50))" >> "$LEASE"
yield=$(field yield)
touch "$T"; a run echo_args.py >/dev/null 2>&1
ok "a call renews the lease up to its last moment only" [ "$(expires)/$(field yield)" = "$yield/$yield" ]
touch "$T"; check "a claim does not extend it" 0 "^Not extended, others wait: $HA \(more\)" a claim 30 more
ok "  past that moment" [ "$(expires)/$(field yield)" = "$yield/$yield" ]
touch "$T"; a claim --keep 30 more >/dev/null 2>&1
ok "  and --keep comes too late" [ "$(expires)/$(field keep)" = "$yield/" ]
touch "$T"; check "a project's app tests do" 0 "^Extended: $HA \(app tests\)" a claim 20 "app tests"
ok "  they run on" [ "$(left)" -gt 1100 ]
touch "$T"; check "  no other claim takes their lease over" 1 "app tests hold the simulator" a claim 10 "a parallel check"
ok "  and it is as it was" [ "$(field reason)/$(($(left) > 1100))" = "app tests/1" ]
held "$HA" 1000 claim "app tests" "yield=$(($(now) + 60))"
touch "$T"; a restore "app tests" auto 1 s1 "installed a build" >/dev/null
ok "  restore afterwards keeps to the last moment" [ "$(expires)" = "$(field yield)" ]
held "$HA" 1000 claim "app tests" "yield=$(($(now) - 5))"
touch "$T"; check "  or releases when that has passed" 0 "^Released: the earlier claim has run out" a restore "app tests" claim "$(($(now) + 900))" s1 outer
no_tickets
held "$HA" 1000 claim long "yield=$(($(now) + 60))"
check "with nobody in line any more it is extended" 0 "^Extended: $HA \(long\)" a claim 30 long
ok "  and has no last moment" [ -z "$(field yield)" ]
rm -f "$LEASE"
check "claim --keep" 0 "^Claimed: $HA \(state\)" a claim --keep 30 state
ok "  is in the lease" [ "$(field keep)" = 1 ]
ok "  and in the log" [ "$(last_log 10)" = "30 state --keep" ]
a claim 40 "state, longer" >/dev/null; a run echo_args.py >/dev/null
ok "  a later claim and call keep it" [ "$(field keep)" = 1 ]
rm -f "$LEASE"

# A lease that runs out inside its holder's call, between the check and the auto lease, with
# b next in line. The renewal's mv takes 4 s here, past the last moment.
held "$HA" 1000 auto "opened a URL"
sed -i '' "s/^expires=.*/expires=$(($(now) + 2))/" "$LEASE"
echo "yield=$(($(now) + 3))" >> "$LEASE"
ticket "$HB" 2
printf '#!/bin/bash\n/bin/mv "$@"; sleep 4\n' > "$FAKE/mv"
chmod +x "$FAKE/mv"
a openurl https://example.com >/dev/null 2>&1
rm "$FAKE/mv"
ok "a call that outlives its lease takes no new one" [ "$(expires)" -le "$(now)" ]
rm -f "$LEASE"; no_tickets

pids=""
handover long 4 1000 claim long; long=$!
handover auto 4 1000 auto "opened a URL"; auto=$!
handover young 4 60 claim young; pids="$pids $!"
handover kept 4 1000 claim kept keep=1; pids="$pids $!"
handover tests 4 1000 claim "app tests"; pids="$pids $!"
handover warned 120 1000 claim warned; pids="$pids $!"
ok "after 15 minutes a waiter sets the lease's last moment" within 10 grep -q ^yield= "$WORK/ho-warned/ios-sim.lease"
ok "  the holder still has it" [ "$(in_ho warned tree)/$(in_ho warned expires)" = "$HA/$(in_ho warned yield)" ]
ok "  with its session, reason and kind" [ "$(in_ho warned session)/$(in_ho warned reason)/$(in_ho warned kind)" = s1/warned/claim ]
ok "  and no lock is left" within 5 [ ! -d "$WORK/ho-warned/ios-sim.lock" ]
finish "$long"; ok "then the waiter gets a long claim" [ "$?/$(in_ho long tree)" = "0/$HB" ]
finish "$auto"; ok "  and a long auto lease" [ "$?/$(in_ho auto tree)" = "0/$HB" ]
ok "  the new lease has no last moment" [ -z "$(in_ho long yield)" ]
ok "  the log says the old one was cut" grep -Eq $'\tlease-expired\t.*kind=claim yield=[0-9]+ reason=long' "$WORK/ho-long/sim-usage.tsv"
check "  the old holder is refused, and told why" 3 "goes to the next in line" env SIM_STATE_DIR="$WORK/ho-long" SIM_HOLDER="$HA" "$SIM" run echo_args.py
sleep 3
# shellcheck disable=SC2086
ok "the other waiters still wait" kill -0 $pids
for i in young kept tests warned; do
  ok "  $i has its ticket" [ "$(ls "$WORK/ho-$i/ios-sim.queue" | wc -l)" -eq 1 ]
done
ok "a lease under 15 minutes is left alone" [ "$(in_ho young tree)/$(in_ho young yield)" = "$HA/" ]
ok "  so is one with --keep" [ "$(in_ho kept tree)/$(in_ho kept yield)" = "$HA/" ]
ok "  and one that runs app tests" [ "$(in_ho tests tree)/$(in_ho tests yield)" = "$HA/" ]
kill $pids 2>/dev/null; for p in $pids; do finish "$p"; done
no_tickets

fi

if [ "$PART" = limits ]; then
# --- Time limit and pipes ---------------------------------------------------------------
if [ -n "$REAL_TIMEOUT" ]; then
  check "a script past SIM_TIMEOUT stops with 124" 124 "hit the 1s limit" env SIM_TIMEOUT=1 SIM_HOLDER="$HA" "$SIM" run sleep.sh
  ok "  sleep timed out" [ "$(last_log 9)" = timeout ]

  # A deliberately stalled tree read under the real navigator. An expired
  # wrapper timeout must free the lock without silently releasing its lease.
  cp "$FAKE/idb" "$WORK/normal-idb"
  cat > "$FAKE/idb" <<'STUB'
#!/bin/bash
touch "$SIM_STATE_DIR/reading"
sleep 8
STUB
  as s1 a claim 5 "timed verification" >/dev/null
  SIM_TIMEOUT=2 SIM_HOLDER="$HA" "$SIM" run navigator.py --find-id page --wait-for 5 > "$WORK/verify.out" 2>&1 &
  verifying=$!
  ok "navigator started its read" within 5 test -e "$STATE/reading"
  check "release hook respects a verification in flight" 1 "running another call" a release-session s1
  check "another holder cannot interrupt verification" 3 "timed verification" b screenshot
  wait_status=0
  wait "$verifying" || wait_status=$?
  ok "interrupted verification returns 124" [ "$wait_status" = 124 ]
  ok "verification timeout releases lock" [ ! -d "$LOCK" ]
  ok "  logged as timeout" [ "$(last_log 9)" = timeout ]
  check "release hook succeeds on retry" 0 "^Released" a release-session s1
  # With fresh five-second verification time after a slow lookup this
  # would run past the hook's eight-second retry window.
  cat > "$FAKE/idb" <<'STUB'
#!/bin/bash
if [ "$2" = tap ]; then
  echo tapped >> "$SIM_STATE_DIR/taps"
elif [ -f "$SIM_STATE_DIR/taps" ]; then
  exec sleep 10
else
  sleep 3.5
  echo '{"type":"Window","frame":{"width":402,"height":874,"x":0,"y":0},"children":[{"type":"Button","AXUniqueId":"open","frame":{"width":20,"height":20,"x":10,"y":20}}]}'
fi
STUB
  as s1 a claim 5 "slow action" >/dev/null
  start=$SECONDS
  check "slow lookup leaves only the balance for verification" 1 "read-timeout" \
    a run navigator.py --find-id open --tap --expect-id destination
  ok "combined action fits the release hook window" [ $((SECONDS - start)) -lt 8 ]
  ok "one dispatch despite stalled verification" [ "$(wc -l < "$STATE/taps")" -eq 1 ]
  check "hook can release after a slow combined action" 0 "^Released" a release-session s1
  cp "$WORK/normal-idb" "$FAKE/idb"
else
  skip "a script past SIM_TIMEOUT stops with 124 (no coreutils timeout)"
fi
a claim 5 "pipe" >/dev/null
lines=$(wc -l < "$LOG")
b screenshot 2>&1 | head -1 >/dev/null
ok "a call piped into head is still logged" [ "$(wc -l < "$LOG")" -eq $((lines + 1)) ]
ok "  as lease-refused" [ "$(last_log 9)" = lease-refused ]
ok "  and leaves no lock" [ ! -d "$LOCK" ]
a release >/dev/null

fi

if [ "$PART" = log ]; then
# --- Usage log --------------------------------------------------------------------------
# One call of each outcome, and one that waits, for the log to hold.
a openurl https://example.com >/dev/null 2>&1
a openurl nope >/dev/null 2>&1                                # usage
b screenshot >/dev/null 2>&1                                  # lease-refused
CLAUDE_CODE_SESSION_ID=seed a claim 5 "seed" >/dev/null 2>&1
a release-session seed --auto-only >/dev/null 2>&1            # kept
a release >/dev/null 2>&1
a claim --wait 5 "seed" >/dev/null 2>&1; a release >/dev/null 2>&1
mkdir "$LOCK"; a release >/dev/null 2>&1; rmdir "$LOCK"       # lock-busy
check "keyboard payload is private" 0 "usage" a run keyboard.py --type=secret --help
ok "keyboard options only" [ "$(last_log 10)" = "--type" ]
check "navigator entry is private" 0 "usage" a run navigator.py --enter-text secret --help
ok "navigator options only" [ "$(last_log 10)" = "--enter-text" ]
# The usage logger runs before argparse, including on rejected command lines.
a run keyboard.py --type --clear >/dev/null 2>&1
ok "keyboard value is not a flag" [ "$(last_log 10)" = "--type" ]
a run navigator.py --enter-text --find-id=secret >/dev/null 2>&1
ok "text payload never gets an ID fingerprint" [ "$(last_log 10)" = "--enter-text" ]
a run navigator.py --find-id --tap >/dev/null 2>&1
ok "missing identifier never hashes the next flag" [ "$(last_log 10)" = "--find-id" ]
a run navigator.py --find-text=--clear --tap --help >/dev/null 2>&1
ok "inline payload leaves the next flag intact" [ "$(last_log 10)" = "--find-text --tap" ]
check "structural flags survive" 0 "usage" a run keyboard.py --clear --dismiss --button home --count 3 --help
ok "structural flags logged" [ "$(last_log 10)" = "--clear --dismiss --button --count" ]
check "no raw selector values" 0 "usage" a run navigator.py --find-id=private-id --tap --expect-id private-id --help
ok "only ID fingerprints logged" grep -Eq '^--find-id#[a-f0-9]{12} --tap --expect-id#[a-f0-9]{12}$' <<<"$(last_log 10)"
ok "repeated IDs group together" [ "$(last_log 10 | cut -d'#' -f2 | cut -d' ' -f1)" = "$(last_log 10 | cut -d'#' -f3)" ]
check "no raw text values" 0 "usage" a run navigator.py --find-exact='private text' --index 2 --force --help
ok "exact text omitted" [ "$(last_log 10)" = "--find-exact --index --force" ]
ok "another script logs option names, not values" logged "--text -o --count" --text secret -o /private/path --count=3
ok "  no positional arguments" logged "" secret https://example.com/?token=secret
ok "  not an option that may be a value" logged "--type" --type --secret
ok "  nor the one after it" logged "--all" --all --type --secret
ok "  but one after an inline value" logged "--text --tap" --text=--secret --tap
ok "  nothing after --" logged "--text" --text a -- --secret
ok "  nor an odd name" logged "--ok" "--my secret" a "-psecret" b --ok
check "gesture.py still logs its numbers" 0 "usage" a run gesture.py --swipe-from 200,235 --swipe-to 200,125 --help
ok "  in full" [ "$(last_log 10)" = "--swipe-from 200,235 --swipe-to 200,125 --help" ]
cat > "$REPO/ios/scripts/navigator.py" <<'PYTHON'
import os
from pathlib import Path
(Path(os.environ["SIM_ARTIFACT_DIR"]) / ".reason").write_text("off-screen")
print("off-screen")
raise SystemExit(1)
PYTHON
check "navigator failure reaches wrapper" 1 "off-screen" a run navigator.py --tap
ok "failure reason logged" [ "$(last_log 11)" = off-screen ]
ok "every log line is well formed" well_formed "$LOG"
ok "the holder column is the folder's name" awk -F '\t' '$3 == "holderA" && $5 == "openurl" { f = 1 } END { exit !f }' "$LOG"
for o in ok fail usage lease-refused lock-busy kept; do
  ok "the log has outcome $o" awk -F '\t' -v o="$o" '$9 == o { f = 1 } END { exit !f }' "$LOG"
done
# Mixed historical and current rows in reverse latency order. Never echo old arguments.
for ms in 200 150 100 50; do
  printf 'old\t%s\tholder\t-\tlegacy-command\t-\t1\t%s\tfail\tprivate-value\n' "$(now)" "$ms" >> "$LOG"
done
check "stats p50 and p95" 0 "^legacy-command +4 +4 +0 +125 +200 +100 +200$" a stats
check "stats includes navigation reasons" 0 "^Reasons:.*off-screen=1" a stats
check "stats identifies old errors" 0 "^Reasons:.*legacy=4" a stats
ok "old arguments stay private" none grep -q private-value <<<"$(a stats)"
check "stats" 0 "run echo_args.py" a stats
check "stats has a row for waits" 0 "^claim --wait +[0-9]+" a stats
check "stats counts outcomes" 0 "lease-refused=[0-9]+" a stats 1
check "stats takes only days" 2 "usage: sim stats" a stats week

# --- restore --------------------------------------------------------
check "restore needs five arguments" 2 "usage: sim restore" a restore mine claim 1 s1
check "restore needs a kind" 2 "usage" a restore mine other 1 s1 r
check "restore needs a number" 2 "usage" a restore mine claim soon s1 r
check "restore with no lease" 0 "^No lease to restore over" a restore mine claim 1 s1 r
as s1 a claim 5 "someone else's" >/dev/null
check "restore keeps a claim with another reason" 0 "^Kept: $HA \(someone else's\)" a restore mine claim 1 s1 r
a release >/dev/null
orig=$(($(now) + 3000))
as s1 a claim 50 "outer" >/dev/null
started=$(field since)
as s2 a claim 60 "mine" >/dev/null
check "restore puts the earlier claim back" 0 "^Restored: $HA \(outer\)" as s2 a restore mine claim "$orig" s1 outer
ok "  with its expiry, session and the first start" [ "$(expires)/$(field session)/$(field since)" = "$orig/s1/$started" ]
as s2 a claim 60 "mine" >/dev/null
check "restore of an auto lease gives 10 minutes" 0 "^Restored: $HA \(installed a build\)" a restore mine auto "$orig" s1 "installed a build"
ok "  of 10 minutes" [ "$(expires)" -le "$(($(now) + 600))" ] && ok "  as auto" [ "$(field kind)" = auto ]
as s2 a claim 60 "mine" >/dev/null
check "restore of a claim that ran out releases" 0 "^Released: the earlier claim has run out" a restore mine claim 1 s1 outer
ok "  logged with how long it was held" grep -Eq '^held:[0-9]+$' <<<"$(last_log 13)"
ok "  free after" [ "$(a who)" = free ]
b claim 5 "b's" >/dev/null
check "restore over another holder's lease is refused" 3 "another worktree" a restore mine claim 1 s1 outer
b release >/dev/null

# --- release and restore do not wait for a busy lock --------------------------------------
mkdir "$LOCK"
t=$SECONDS
check "release does not wait for a busy lock" 1 "running another call" a release
check "restore does not wait for a busy lock" 1 "running another call" a restore mine claim 1 s1 r
ok "  both fail at once" [ $((SECONDS - t)) -lt 3 ]
rmdir "$LOCK"

# --- shell --------------------------------------------------------------------------------
check "shell needs a command" 2 "usage: sim shell" a shell
check "shell runs in the holder folder" 0 "^$HA$" a shell pwd
ok "  logged without its command, which can carry typed text" [ "$(last_log 5)/$(last_log 10)" = "shell/" ]
mkdir "$LOCK"
check "shell takes no lock" 0 "^hi$" a shell 'echo hi'
rmdir "$LOCK"
check "shell gives the command's exit status" 3 "" a shell 'exit 3'

# --- Project scripts -----------------------------------------------------------------------
PROJ="$WORK/project-scripts"
mkdir -p "$PROJ"
printf 'print("project copy")\n' > "$PROJ/echo_args.py"
printf 'import common, os\nprint("common:", os.path.dirname(common.__file__))\n' > "$PROJ/uses_common.py"
check "a project script runs" 0 "^common: $REPO/ios/scripts/common$" p run uses_common.py
ok "  and imports the shared common/" true
check "a project script comes before the shared one" 0 "^project copy$" p run echo_args.py
check "  only for that project" 0 "^args: $" a run echo_args.py
check "a shared script still runs" 0 "^install: " p run app_launcher.py
check "the list of scripts has both" 2 "uses_common\.py.*|echo_args\.py.*uses_common" p run nope.py
check "SIM_PROJECT_SCRIPTS must be a directory" 2 "SIM_PROJECT_SCRIPTS is not a directory" env SIM_PROJECT_SCRIPTS="$WORK/nope" SIM_HOLDER="$HA" "$SIM" who
ln -s "$PROJ" "$WORK/proj-link"
check "SIM_PROJECT_SCRIPTS through a link" 0 "^project copy$" env SIM_PROJECT_SCRIPTS="$WORK/proj-link" SIM_HOLDER="$HA" "$SIM" run echo_args.py

# --- The usage log's new fields -------------------------------------------------------------
printf 'import sys\nprint("starting")\nprint("Error: element not found: Save")\nsys.exit(1)\n' > "$REPO/ios/scripts/fails_stdout.py"
printf 'import sys\nprint("out line")\nsys.stderr.write("first\\nidb: tap failed\\n\\n")\nsys.exit(2)\n' > "$REPO/ios/scripts/fails_stderr.py"
check "a failed script's stdout still shows" 1 "Error: element not found: Save" a run fails_stdout.py
ok "  its reason is its exit status" [ "$(last_log 11)" = exit-1 ]
ok "  and no output line is logged" none grep -q "element not found" "$LOG"
check "a failed script's stderr still shows" 2 "idb: tap failed" a run fails_stderr.py
ok "  stdout goes to stdout" grep -q "^out line$" <<<"$(a run fails_stderr.py 2>/dev/null)"
ok "  stderr to stderr" grep -q "idb: tap failed" <<<"$(a run fails_stderr.py 2>&1 >/dev/null)"
a run echo_args.py >/dev/null
ok "a call that succeeds has empty new fields" [ "$(last_log 11)/$(last_log 12)/$(last_log 13)/$(last_log 14)/$(last_log 15)" = "-/-/-/-/-" ]
lines=$(wc -l < "$LOG")
a run fails_stdout.py 2>&1 | head -1 >/dev/null
ok "a failed script piped into head is still logged" [ "$(wc -l < "$LOG")" -eq $((lines + 1)) ]
ok "  with its status" [ "$(last_log 7)/$(last_log 11)" = "1/exit-1" ]
a run echo_args.py | head -1 >/dev/null
ok "a script that succeeds into a closed pipe is logged" [ "$(last_log 5)/$(last_log 6)" = "run/echo_args.py" ]
if [ -n "$REAL_TIMEOUT" ]; then
  env SIM_TIMEOUT=1 SIM_HOLDER="$HA" "$SIM" run sleep.sh >/dev/null 2>&1
  ok "a timeout's reason" [ "$(last_log 11)" = timeout ]
fi
check "a usage error" 2 "" a run nope.py
ok "  has reason usage" [ "$(last_log 11)" = usage ]

a claim 5 "holding" >/dev/null
ok "a claim logs its minutes and reason" [ "$(last_log 10)/$(last_log 13)" = "5 holding/claim:5" ]
a release >/dev/null
a claim 5 $'a tab\there and\na line break' >/dev/null
ok "a reason with a tab and a line break moves no field" [ "$(last_log 13)" = claim:5 ]
ok "  and the line is well formed" well_formed <<<"$(tail -1 "$LOG")"
a claim 5 "holding" >/dev/null
a claim 9 "more" >/dev/null
ok "an extension says so" [ "$(last_log 13)" = "extend:9" ]
b run echo_args.py >/dev/null 2>&1
ok "a refusal names the holder" [ "$(last_log 9)/$(last_log 12)" = "lease-refused/holderA" ]
ok "  with reason lease-refused" [ "$(last_log 11)" = lease-refused ]
printf 'tree=%s\nexpires=%s\nkind=claim\nreason=r\nsession=s\nsince=%s\n' "$HA" "$(($(now) + 600))" "$(($(now) - 120))" > "$LEASE"
a release >/dev/null
ok "a release logs how long the lease was held" grep -Eq '^held:12[0-9]$' <<<"$(last_log 13)"
printf 'tree=%s\nexpires=%s\nkind=claim\nreason=r\nsession=s\n' "$HA" "$(($(now) + 600))" > "$LEASE"
a release >/dev/null
ok "  or ? when the lease has no start (an old sim.sh wrote it)" [ "$(last_log 13)" = "held:?" ]
auto_lease "$HA" s1
as s1 a release-session s1 >/dev/null
ok "release-session logs it too" [ "$(last_log 13)" = "held:?" ]
started=$(($(now) - 300))
before=$(($(now) + 30))
printf 'tree=%s\nexpires=%s\nkind=auto\nreason=r\nsession=s\nsince=%s\n' "$HA" "$before" "$started" > "$LEASE"
a run echo_args.py >/dev/null
ok "a renewal keeps the lease's start" [ "$(field since)" = "$started" ]
ok "  and did renew it" [ "$(expires)" -gt "$before" ]
a release >/dev/null
mkdir "$LOCK"; echo "x@mac pid=7 tree=mini.sh clean feat-x" > "$LOCK/owner"
a run echo_args.py >/dev/null 2>&1
ok "a busy lock names its owner's holder" [ "$(last_log 9)/$(last_log 12)" = "lock-busy/mini.sh clean feat-x" ]
echo "x@mac pid=7 idle-shutdown" > "$LOCK/owner"
a run echo_args.py >/dev/null 2>&1
ok "  or what holds it" [ "$(last_log 12)" = idle-shutdown ]
rm -r "$LOCK"
no_tickets; ticket "$HB" 3
a claim 5 "cut in" >/dev/null 2>&1
ok "a refusal by the line names who is next" [ "$(last_log 9)/$(last_log 12)" = "lease-refused/holderB" ]
no_tickets
a openurl https://example.com >/dev/null
ok "openurl's lease is logged" [ "$(last_log 13)" = auto ]
a release >/dev/null
env FAKE_OPENURL_EXIT=5 SIM_HOLDER="$HA" "$SIM" openurl https://example.com >/dev/null 2>&1
ok "a failed openurl logs no lease, as it keeps none" [ "$(last_log 13)" = - ]
env FAKE_INSTALL=1 SIM_HOLDER="$HA" "$SIM" install "$WORK/Fake.app" >/dev/null 2>&1
ok "  nor does a failed install" [ "$(last_log 13)" = - ]
devices Booted Booted
a screenshot >/dev/null 2>&1
ok "a device that does not resolve fails with exit-1" [ "$(last_log 9)/$(last_log 11)" = fail/exit-1 ]
devices Shutdown Shutdown
a boot >/dev/null
ok "a cold boot says so, with the free memory" grep -Eq '^cold/[0-9]+$' <<<"$(last_log 14)/$(last_log 15)"
a boot >/dev/null
ok "a warm boot does not measure" [ "$(last_log 14)/$(last_log 15)" = "warm/-" ]
a boot --restart >/dev/null
ok "a restart" grep -Eq '^restart/[0-9]+$' <<<"$(last_log 14)/$(last_log 15)"
devices Booted Shutdown

# --- Leases that run out ---------------------------------------------------------------------
x0=$(xcount)
lines=$(grep -c . "$LOG")
printf 'tree=%s\nexpires=%s\nkind=claim\nreason=forgot\tit\nsession=s3\nsince=%s\n' "$HB" "$(($(now) - 100))" "$(($(now) - 1300))" > "$LEASE"
a who >/dev/null
ok "who does not log an expired lease" [ "$(xcount)" = "$x0" ]
lines=$(grep -c . "$LOG")
a run echo_args.py >/dev/null
xl=$(grep $'\tlease-expired\t' "$LOG" | tail -1)
ok "the next call that locks logs it" [ "$(xcount)" = $((x0 + 1)) ]
ok "  as its holder and session" [ "$(cut -f3,4 <<<"$xl")" = "holderB"$'\t'"s3" ]
ok "  held up to its expiry" [ "$(cut -f13 <<<"$xl")" = held:1200 ]
ok "  with fields 6 to 9" [ "$(cut -f6-9 <<<"$xl")" = "-"$'\t'"0"$'\t'"0"$'\t'"expired" ]
ok "  and its reason's tab moves no field" well_formed <<<"$xl"
ok "  then removes the file" [ ! -f "$LEASE" ]
ok "  the call is logged as well" [ "$(grep -c . "$LOG")" -eq $((lines + 2)) ]
a run echo_args.py >/dev/null
ok "  and only once" [ "$(xcount)" = $((x0 + 1)) ]
mkdir "$WORK/soon-gone"
SIM_HOLDER="$WORK/soon-gone" "$SIM" claim 5 "then gone" >/dev/null
rmdir "$WORK/soon-gone"
a claim 5 "mine" >/dev/null
ok "a lease whose holder folder is gone is logged" [ "$(grep $'\tlease-expired\t' "$LOG" | tail -1 | cut -f3)" = soon-gone ]
ok "  and the claim goes ahead" [ "$(field tree)" = "$HA" ]
a release >/dev/null
printf 'tree=%s\nexpires=$(touch %s)\n' "$HA" "$WORK/sourced2" > "$LEASE"
a run echo_args.py >/dev/null
ok "a malformed lease is not logged" [ "$(xcount)" = $((x0 + 2)) ]
ok "  nor executed" [ ! -e "$WORK/sourced2" ]
rm -f "$LEASE"
printf 'tree=%s\nexpires=%s\nkind=claim\nreason=r\nsession=s\n' "$HB" "$(($(now) - 5))" > "$LEASE"
a claim 5 "x" >/dev/null
ok "an expired lease with no start is held:?" [ "$(grep $'\tlease-expired\t' "$LOG" | tail -1 | cut -f13)" = "held:?" ]
a release >/dev/null

# --- What wrappers check for ---------------------------------------------------------------------
# A project's wrapper greps ~/bin/sim for these to tell whether it is new enough.
ok "bin/sim defines wait_claim at the start of a line" grep -q '^wait_claim()' "$REPO/bin/sim"
ok "bin/sim defines cmd_restore at the start of a line" grep -q '^cmd_restore()' "$REPO/bin/sim"

# --- stats --------------------------------------------------------------------------------------
check "stats has p50 and p95 columns" 0 "max ms +p50 ms +p95 ms" a stats
check "stats lists who refused" 0 "^ +[0-9]+  lease-refused +holderA$" a stats
check "stats counts failure reasons" 0 "^Reasons:.* exit-1=[0-9]+" a stats
check "stats counts leases that ran out" 0 "^Leases that ran out: [0-9]+, held [0-9]+ min on average$" a stats
ok "  and leaves them out of the table" none grep -q '^lease-expired' <<<"$(a stats)"

# The waits and holds, on a log made by hand. alpha holds from 1600 to 1000 s ago and beta
# from 900 to 500, cut short. A waiter spans 1200 to 900, a second one gives up.
ST="$WORK/stats"; mkdir -p "$ST"; n=$(now)
row 1000 alpha release - 0 20 - held:600
row 480 beta lease-expired - 0 0 "expires=$((n - 500)) kind=claim yield=$((n - 500)) reason=private-value" held:400
row 900 beta claim --wait 0 300250 "5 private-value" claim:5
row 500 gamma claim --wait 3 120000 "5 x" -
row 400 gamma claim --wait 0 150 "5 found it free" claim:5
row 691200 delta claim --wait 0 600000 "5 x" claim:5
row 1100 alpha run navigator.py 0 60250 - -
row 1050 alpha shell - 0 30000 - -
# During the app tests, so their time.
row 1210 alpha run navigator.py 0 10000 - -
# Ran out before its last moment, so not cut short.
row 300 epsilon lease-expired - 0 0 "expires=$((n - 300)) kind=claim yield=$((n - 200)) reason=x" held:100
# Its folder went before the lease ran out, with a waiter in line.
row 200 zeta lease-expired - 0 0 "expires=$((n + 1200)) kind=auto reason=x" held:50
row 210 gamma claim --wait 0 30000 "5 x" claim:5
# Noticed in the last 7 days, but over before them.
row 600000 theta lease-expired - 0 0 "expires=$((n - 620000)) kind=auto reason=x" held:500
# No number where one belongs.
row 600 gamma claim --wait 0 bad "5 x" claim:5
row 1100 other run navigator.py 0 60000 - -
printf 't\t%s\talpha\t-\tpass\t0\t120\t1\t1\tu\t-\t65\n' "$((n - 1200))" > "$ST/app-tests.tsv"
printf 't\t%s\talpha\t-\tpass\t0\t50\t1\t1\tu\t-\n' "$((n - 5000))" >> "$ST/app-tests.tsv"
line=$(env SIM_STATE_DIR="$ST" SIM_HOLDER="$HA" "$SIM" stats 2>&1)
says "stats counts the waits" "^Waits in line: 4, 0\.3 h in all, 1 gave up"
says "  by week" "^  0 to 7 +3 +2\.0 +5\.0 +7\.5$"
says "  and the week before" "^  7 to 14 +1 +10\.0 +10\.0 +10\.0$"
says "  with who held it meanwhile" "^ +3\.3  alpha$"
says "  each for its own part" "^ +2\.0  beta$"
says "  up to when its folder went" "^ +0\.5  zeta$"
says "  and what no line covers" "^ +11\.7  \(no record\)$"
says "stats sums up the holds" "^Holds: 5, 0\.5 h in all, median 6\.7 min, longest 10\.0 min\. 1 cut short"
says "  and what they were spent on" "^  spent on: sim calls 4%, app tests 7%, neither 89%$"
says "stats has the app-test builds" "^App-test builds: 1, median 65 s, longest 65 s$"
ok "  no reason is shown" none grep -q private-value <<<"$line"
mkdir -p "$ST/alone"; cp "$ST/sim-usage.tsv" "$ST/alone/"
line=$(env SIM_STATE_DIR="$ST/alone" SIM_HOLDER="$HA" "$SIM" stats 7 2>&1)
says "stats does without the app-test log" "app tests 0%, neither 94%$"
says "  and to the holds that ended in its days" "^Holds: 4, "
ok "  and keeps to its days" none grep -q "^  7 to 14" <<<"$line"

fi

if [ "$PART" = safari ]; then
# --- Safari stops when a lease ends -------------------------------------------
SAFARI_STOP="xcrun simctl terminate $DT_UDID com.apple.mobilesafari"
devices Booted Shutdown
a openurl https://example.com >/dev/null
: > "$XLOG"
check "release stops Safari" 0 "^Released\.$" a release
ok "  on the resolved udid" stopped
ok "  never on booted" none grep -q "terminate booted" "$XLOG"
ok "  and prints nothing more" [ "$(a claim 5 x >/dev/null; a release 2>&1)" = Released. ]
a claim 5 "x" >/dev/null
check "Safari not running is no failure" 0 "^Released\.$" env FAKE_TERMINATE_EXIT=3 SIM_HOLDER="$HA" "$SIM" release
ok "  and the release is logged ok" [ "$(last_log 5)/$(last_log 9)" = release/ok ]
a claim 5 "x" >/dev/null
devices Shutdown Shutdown
: > "$XLOG"
check "a device that is down is skipped" 0 "^Released\.$" a release
ok "  with no terminate" none grep -q terminate "$XLOG"
a claim 5 "x" >/dev/null
devices Booted Booted
: > "$XLOG"
check "a device that does not resolve is skipped" 0 "^Released\.$" a release
ok "  with no terminate" none grep -q terminate "$XLOG"
devices Booted Shutdown
: > "$XLOG"
check "no lease to release stops nothing" 0 "^No lease" a release
ok "  with no terminate" none grep -q terminate "$XLOG"
if [ -n "$REAL_TIMEOUT" ]; then
  a claim 5 "x" >/dev/null
  t=$SECONDS
  check "a terminate that hangs does not hold up a release" 0 "^Released\.$" env FAKE_TERMINATE_SLEEP=30 SIM_HOLDER="$HA" "$SIM" release
  ok "  it is stopped within seconds" [ $((SECONDS - t)) -lt 8 ]
  ok "  and leaves no lock" [ ! -d "$LOCK" ]
else
  skip "a terminate that hangs does not hold up a release (no coreutils timeout)"
fi

b claim 5 "b's check" >/dev/null
: > "$XLOG"
check "another holder's live lease: release is refused" 3 "another worktree" a release
check "  release-session keeps it" 0 "^Kept: another worktree" as s1 a release-session s1
a run echo_args.py >/dev/null 2>&1
ok "  and nothing stops Safari under it" none grep -q terminate "$XLOG"
b release >/dev/null
as s1 a claim 5 "s1's" >/dev/null
: > "$XLOG"
a release-session s2 >/dev/null
ok "release-session that keeps the lease stops nothing" none grep -q terminate "$XLOG"
a release-session s1 --auto-only >/dev/null 2>&1
ok "  nor does --auto-only that keeps a claim" none grep -q terminate "$XLOG"
check "release-session that releases stops Safari" 0 "^Released\.$" a release-session s1
ok "  on the resolved udid" stopped

expired_lease "$HB" s3
: > "$XLOG"
check "another holder's call after a lease ran out" 0 "^args: " a run echo_args.py
ok "  stops Safari" stopped
ok "  as the lease-expired line is logged" [ "$(grep $'\tlease-expired\t' "$LOG" | tail -1 | cut -f3)" = holderB ]
: > "$XLOG"
a run echo_args.py >/dev/null
ok "  and only once" none grep -q terminate "$XLOG"
expired_lease "$HA" s3
: > "$XLOG"
a screenshot >/dev/null
ok "the holder's own call after its lease ran out keeps its page" none grep -q terminate "$XLOG"
expired_lease "$HA" s3
: > "$XLOG"
check "the holder's own release after its lease ran out" 0 "^No lease" a release
ok "  stops Safari" stopped
expired_lease "$HA" s3
: > "$XLOG"
a release-session s4 >/dev/null
ok "  a release-session of another session does not" none grep -q terminate "$XLOG"
expired_lease "$HA" s3
: > "$XLOG"
a release-session s3 >/dev/null
ok "  the session's own does" stopped
expired_lease "$HB" s3
: > "$XLOG"
a claim 5 "after b" >/dev/null
ok "a claim after another holder's lease ran out stops Safari" stopped
a release >/dev/null

# The holder notices its own lapsed lease first and never releases (the device test,
# 2026-12-21): the stop waits for another holder's call.
PENDING="$STATE/sim-safari.pending"
expired_lease "$HA" s3
: > "$XLOG"
as s3 a who >/dev/null
ok "who notices no expiry" [ -f "$LEASE" ]
as s3 a screenshot >/dev/null
ok "the holder's own call after its lease ran out stops nothing" none grep -q terminate "$XLOG"
ok "  and leaves the stop pending" [ -f "$PENDING" ]
ok "  named for its holder and session" [ "$(cat "$PENDING" | tr '\n' ' ')" = "tree=$HA session=s3 " ]
as s3 a run echo_args.py >/dev/null
as s3 a claim 5 "still mine" >/dev/null
a release-session s4 >/dev/null 2>&1
ok "  its further calls and claim keep it pending" [ -f "$PENDING" ] && ok "  and stop nothing" none grep -q terminate "$XLOG"
a release >/dev/null
ok "  its release stops Safari once" [ "$(stops)" = 1 ]
ok "  and clears it" [ ! -f "$PENDING" ]
expired_lease "$HA" s3
a screenshot >/dev/null
: > "$XLOG"
check "then another holder's call" 0 "^args: " as s9 b run echo_args.py
ok "  stops Safari" [ "$(stops)" = 1 ]
ok "  and clears the pending stop" [ ! -f "$PENDING" ]
: > "$XLOG"
b screenshot >/dev/null
ok "  so the next call stops nothing" none grep -q terminate "$XLOG"
expired_lease "$HA" s3
a who >/dev/null; a screenshot >/dev/null
: > "$XLOG"
c release >/dev/null
ok "another holder's release with no lease stops it too" [ "$(stops)" = 1 ]

expired_lease "$HA" s3
a screenshot >/dev/null
a openurl https://example.com >/dev/null
: > "$XLOG"
check "a new lease of that holder in between: another holder is refused" 3 "another worktree" b screenshot
ok "  and Safari keeps running" none grep -q terminate "$XLOG"
ok "  the stop stays pending" [ -f "$PENDING" ]
a release >/dev/null
ok "  the holder's release stops it" [ "$(stops)" = 1 ]
ok "  and clears it" [ ! -f "$PENDING" ]
expired_lease "$HA" s3
a screenshot >/dev/null
a openurl https://example.com >/dev/null
printf 'tree=%s\nexpires=%s\nkind=auto\nreason=opened a URL\nsession=s3\n' "$HA" "$(($(now) - 5))" > "$LEASE"
: > "$XLOG"
b screenshot >/dev/null
ok "  or another holder's call once that lease ran out too, once" [ "$(stops)" = 1 ]
ok "  and clears it" [ ! -f "$PENDING" ]

expired_lease "$HA" s3
a screenshot >/dev/null
printf 'tree=%s\nexpires=%s\nkind=claim\nreason=old sim.sh\nsession=s8\n' "$HC" "$(($(now) + 600))" > "$LEASE"
: > "$XLOG"
check "a live lease from an old sim.sh copy: the pending holder's release is refused" 3 "another worktree" a release
check "  its release-session keeps it" 0 "^Kept: another worktree" a release-session s3
c who >/dev/null
ok "  and nothing stops Safari" none grep -q terminate "$XLOG"
c release >/dev/null
ok "  that lease's release stops it" [ "$(stops)" = 1 ]
ok "  and clears it" [ ! -f "$PENDING" ]

expired_lease "$HA" s3
a screenshot >/dev/null
: > "$XLOG"
a release-session s4 >/dev/null
ok "a pending stop: another session's release-session keeps it" [ -f "$PENDING" ]
a release-session s3 >/dev/null
ok "  the session that took the lease stops it" [ "$(stops)" = 1 ]
ok "  and clears it" [ ! -f "$PENDING" ]

as s2 a claim 60 "mine" >/dev/null
a restore mine claim 1 s1 outer >/dev/null
ok "a restore whose earlier claim ran out leaves a stop pending" [ -f "$PENDING" ]
: > "$XLOG"
b screenshot >/dev/null
ok "  for another holder's call" [ "$(stops)" = 1 ]
ok "every log line is well formed after the pending stops" well_formed "$LOG"

fi

if [ "$PART" = settings ]; then
# --- ui: device settings and the lock button ----------------------------------
check "ui needs an option" 2 "usage: sim ui appearance" a ui
for bad in "appearance blue" "appearance dark more" "content_size huge" "button" \
  "button home" "button lock --duration 99" "button lock --duration" "button lock --hold 1" \
  "increase_contrast enabled" "exec ls"; do
  check "ui refuses '$bad'" 2 "usage: sim ui" a ui $bad
done
ok "  logged as usage" [ "$(last_log 5)/$(last_log 9)" = ui/usage ]
: > "$XLOG"
check "ui appearance reads it" 0 "^fake appearance$" a ui appearance
ok "  on the resolved udid" grep -qx "xcrun simctl ui $DT_UDID appearance" "$XLOG"
ok "  never on booted" none grep -q "ui booted" "$XLOG"
ok "  logged as ui appearance" [ "$(last_log 5)/$(last_log 6)/$(last_log 9)" = ui/appearance/ok ]
check "  and takes no lease" 0 "^free$" a who
check "ui content_size reads it" 0 "^fake content_size$" a ui content_size
check "  and takes no lease" 0 "^free$" a who
: > "$XLOG"
check "ui appearance dark" 0 "^Set: appearance dark$" a ui appearance dark
ok "  on the resolved udid" grep -qx "xcrun simctl ui $DT_UDID appearance dark" "$XLOG"
ok "  logs it" [ "$(last_log 10)/$(last_log 13)" = dark/auto ]
check "  takes the 10-minute lease" 0 "^auto [0-9]+ - changed a device setting$" a who --raw
check "  another holder's ui is refused" 3 "another worktree" b ui appearance light
check "  even a read" 3 "another worktree" b ui appearance
ok "  and reaches no xcrun" [ "$(grep -c 'simctl ui' "$XLOG")" = 1 ]
: > "$XLOG"
check "ui content_size accessibility-medium" 0 "^Set: content_size accessibility-medium$" a ui content_size accessibility-medium
ok "  on the resolved udid" grep -qx "xcrun simctl ui $DT_UDID content_size accessibility-medium" "$XLOG"
check "  renews the holder's lease, which stays auto" 0 "^auto " a who --raw
check "ui content_size increment" 0 "^Set: " a ui content_size increment
a release >/dev/null
: > "$ILOG"
check "ui button lock" 0 "^Pressed: lock$" a ui button lock
ok "  through idb on the resolved udid" grep -qx "idb ui button LOCK --udid $DT_UDID" "$ILOG"
check "  takes the 10-minute lease" 0 "^auto [0-9]+ - pressed the lock button$" a who --raw
check "ui button LOCK --duration 0.05 wakes" 0 "^Pressed: lock for 0.05 s$" a ui button LOCK --duration 0.05
ok "  with its duration" grep -qx "idb ui button LOCK --udid $DT_UDID --duration 0.05" "$ILOG"
ok "  logged as ui button" [ "$(last_log 5)/$(last_log 6)/$(last_log 10)" = "ui/button/LOCK --duration 0.05" ]
a release >/dev/null
check "a failed ui change on a free device" 1 "ui appearance failed" env FAKE_UI_EXIT=4 SIM_HOLDER="$HA" "$SIM" ui appearance dark
check "  gives the lease back" 0 "^free$" a who
a claim 5 "my check" >/dev/null
check "a failed ui change under a claim" 1 "" env FAKE_UI_EXIT=4 SIM_HOLDER="$HA" "$SIM" ui appearance dark
check "  keeps the claim" 0 "held by $HA \(my check\)" a who
a release >/dev/null
no_tickets; ticket "$HB" 3
check "free, but b is next: ui is refused" 3 "next in line" a ui appearance dark
no_tickets
mkdir "$LOCK"
check "ui waits for the lock, then gives up" 1 "running another call" a ui appearance
rmdir "$LOCK"
ok "every log line is still well formed" well_formed "$LOG"

# --- A session refused by its own lease ---------------------------------------
as s1 a claim 5 "s1 in a" >/dev/null
: > "$XLOG"
check "the same session from another folder is refused" 3 "^ERROR: this Claude session already holds the simulator, from another folder:$" as s1 b screenshot
check "  and told where" 3 "^  $HA \(s1 in a\)" as s1 b screenshot
check "  and what to do" 3 "SIM_HOLDER=$HA sim release" as s1 b run echo_args.py
ok "  and reaches no xcrun" [ ! -s "$XLOG" ]
ok "  logged as lease-refused, by holderA, reason same-session" \
  [ "$(last_log 9)/$(last_log 12)/$(last_log 11)" = lease-refused/holderA/same-session ]
check "  its release from there is refused the same way" 3 "this Claude session" as s1 b release
check "  and its claim" 3 "this Claude session" as s1 b claim 5 "again"
check "  and its restore" 3 "this Claude session" as s1 b restore mine claim 1 s1 r
check "another session keeps the old message" 3 "^ERROR: another worktree holds the simulator:$" as s2 b screenshot
ok "  with reason lease-refused" [ "$(last_log 11)" = lease-refused ]
check "no session keeps the old message" 3 "another worktree" b screenshot
check "the session's own folder still passes" 0 "^args: " as s1 a run echo_args.py
a release >/dev/null
a claim 5 "no session" >/dev/null
check "a lease with no session and a caller with -: the old message" 3 "another worktree" as - b screenshot
a release >/dev/null
check "stats counts same-session refusals" 0 "^Reasons:.* same-session=[0-9]+" a stats
ok "every log line is well formed after the new refusals" well_formed "$LOG"

# --- Interop with an older copy ------------------------------------------------------------------
if [ -f "$OLD_SIM" ]; then
  OLD_ROOT=$(cd "$(dirname "$OLD_SIM")/../../../.." && pwd -P)
  # Its names, as a Mac that still runs it has them in the config.
  echo "ios_state_name=$OLD_SIM_NAME" > "$WORK/old-config"
  export SIM_CONFIG="$WORK/old-config"
  LEASE="$STATE/$OLD_SIM_NAME.lease" LOCK="$STATE/$OLD_SIM_NAME.lock" QUEUE="$STATE/$OLD_SIM_NAME.queue"
  old() { JV_SIM_STATE_DIR="$STATE" bash "$OLD_SIM" "$@"; }
  a claim 5 "from sim" >/dev/null
  check "interop: sim.sh sees a sim lease" 0 "^held by $HA \(from sim\)" old who
  check "  as another worktree's" 0 "^other$" old who --raw
  check "  and its claim is refused" 3 "another worktree holds the simulator" old claim 5 "old"
  check "  and its release" 3 "another worktree" old release
  a release >/dev/null
  check "interop: sim.sh claims a free device" 0 "^Claimed: $OLD_ROOT \(from old\)" old claim 5 "from old"
  check "  sim sees it" 0 "^held by $OLD_ROOT \(from old\)" a who
  check "  as another holder's" 0 "^other$" a who --raw
  check "  sim boot is refused" 3 "another worktree" a boot
  check "  sim openurl is refused" 3 "another worktree" a openurl https://example.com
  check "  sim claim is refused" 3 "another worktree" a claim 5 "mine"
  check "  sim release is refused" 3 "another worktree" a release
  wait_bg "$HA" oldw; oldw=$W
  ok "  sim waits in line for it" said oldw "^Queued: 1st in line. Held by $(basename "$OLD_ROOT"),"
  check "  sim.sh releases it" 0 "^Released" old release
  finish "$oldw"; ok "  and the waiter claims" [ "$?/$(field tree)" = "0/$HA" ]
  check "  which sim.sh respects" 3 "another worktree holds the simulator" old claim 5 "old"
  a release >/dev/null
  check "interop: the same folder is the same holder" 0 "^claim [0-9]+ - shared$" \
    sh -c "SIM_HOLDER='$OLD_ROOT' '$SIM' claim 5 shared >/dev/null && JV_SIM_STATE_DIR='$STATE' bash '$OLD_SIM' who --raw"
  check "  and sim.sh can release it" 0 "^Released" old release
  mkdir "$LOCK"
  check "interop: sim's lock stops sim.sh" 1 "running another call" old claim 5 "x"
  rmdir "$LOCK"
  check "interop: sim.sh's stats reads sim's lines" 0 "openurl" old stats
  ok "interop: the old sim.sh's lines and sim's are all well formed" well_formed "$LOG"
else
  skip "interop with an older copy: set OLD_SIM_SH and OLD_SIM_NAME"
fi
fi

echo "$passed passed, $failed failed."
[ "$failed" -eq 0 ]
