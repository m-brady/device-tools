#!/usr/bin/env bash
#
# Tests `sim idle-shutdown` without touching the simulator, on any
# Mac, so it is safe while a session is using the device:
#
#   bash tests/sim-idle-check.sh
#
# SIM_STATE_DIR points the lock, the lease and the usage log at a temporary folder, and
# fake xcrun, ps and pgrep come first on PATH. The fake device's state is files in that
# folder: `booted`, `etime` (its launchd_sim's elapsed time), `xcodebuild`, and
# `lingering` (a launchd_sim still running after the device reads Shutdown). A shutdown
# leaves `shutdown` holding the UDID it was given. SIM_DEVICES_DIR points the poster
# cache prune at a fake device tree.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
SIM="$ROOT/bin/sim"
# Each step checked on its own: bash 3.2 runs `cd ""` as a no-op that succeeds, so a
# failed mktemp inside one $(cd ...) would set WORK to this folder for the rm -r below.
WORK=$(mktemp -d "${TMPDIR:-/tmp}/sim-idle-check.XXXXXX") || exit 1
WORK=$(cd "$WORK" && pwd -P) || exit 1
trap 'rm -r "$WORK"' EXIT

unset JV_SIM_STATE_DIR JV_SIM_DEVICE SIM_DEVICE SIM_UDID SIM_POSTER_WARN_KB SIM_PROJECT_SCRIPTS CLAUDE_CODE_SESSION_ID
export SIM_STATE_DIR="$WORK/state"
# An empty config, so this Mac's own does not count.
export SIM_CONFIG="$WORK/config"
: > "$SIM_CONFIG"
export SIM_DEVICES_DIR="$WORK/devices"
export SIM_PATH_PREFIX="$WORK/bin"
export SIM_HOLDER="$WORK/sim-idle"
S=$SIM_STATE_DIR
LOG="$S/sim-usage.tsv"
UDID=11111111-2222-3333-4444-555555555555
OTHER=66666666-7777-8888-9999-AAAAAAAAAAAA
DEV=$SIM_DEVICES_DIR
ROOT_HOLDER=$SIM_HOLDER
mkdir -p "$S" "$WORK/bin" "$WORK/other-tree" "$SIM_HOLDER"

cat > "$WORK/bin/xcrun" <<EOF
#!/bin/sh
S="$S"
case "\$*" in
  "simctl list devices"*)
    echo "== Devices =="
    echo "-- iOS 27.0 --"
    if [ -f "\$S/booted" ]; then state=Booted; else state=Shutdown; fi
    echo "    device-tools ($UDID) (\$state) "
    ;;
  "simctl shutdown "*)
    # A shutdown must happen under the lock, and the case may ask it to fail.
    [ -d "\$S/ios-sim.lock" ] || { echo "fake xcrun: shutdown without the lock" >&2; exit 9; }
    [ ! -f "\$S/shutdown-fails" ] || { echo "fake xcrun: shutdown failed" >&2; exit 1; }
    echo "\$3" > "\$S/shutdown"
    rm -f "\$S/booted"
    ;;
  "simctl terminate "*)
    # Safari stops only under the lock, on a booted device.
    [ -d "\$S/ios-sim.lock" ] || { echo "fake xcrun: terminate without the lock" >&2; exit 9; }
    echo "\$3 \$4" >> "\$S/terminate-calls"
    [ -f "\$S/booted" ] || exit 1
    echo "\$3 \$4" > "\$S/terminated"
    ;;
  *) echo "fake xcrun: \$*" >&2; exit 1 ;;
esac
EOF
cat > "$WORK/bin/ps" <<EOF
#!/bin/sh
echo "    01:00 /sbin/launchd"
{ [ -f "$S/booted" ] || [ -f "$S/lingering" ]; } && echo "\$(cat "$S/etime") launchd_sim /Users/x/Library/Developer/CoreSimulator/Devices/$UDID/data/var/run/launchd_bootstrap.plist"
# The real list goes on far past launchd_sim, more than a pipe holds. A reader that
# stops early breaks the pipe, and sim ignores SIGPIPE, so ps fails as the real one
# did under launchd.
i=0
while [ \$i -lt 3000 ]; do
  echo "    00:01 /usr/libexec/some-daemon-with-a-long-name --and --some --arguments \$i" || exit 1
  i=\$((i + 1))
done
exit 0
EOF
cat > "$WORK/bin/pgrep" <<EOF
#!/bin/sh
[ ! -f "$S/pgrep-error" ] || exit 3
[ -f "$S/xcodebuild" ]
EOF
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"
# The state folder hides the real lock and lease, so a real xcrun here could shut the
# real device down under someone's claim. Stop unless every fake comes first.
for c in xcrun ps pgrep; do
  if [ "$(command -v "$c")" != "$WORK/bin/$c" ]; then
    echo "sim-idle-check: the fake $c is not first on PATH; stopped before sim ran" >&2
    exit 1
  fi
done

passed=0
failed=0

# check NAME WANT_EXIT EXPECT [shut|kept] ARGS...: runs idle-shutdown ARGS, and checks the
# exit, the output, and whether the device was shut down.
check() {
  local name=$1 want=$2 expect=$3 device=$4 out status=0 ok=1
  shift 4
  out=$("$SIM" idle-shutdown "$@" 2>&1) || status=$?
  [ "$status" -eq "$want" ] || ok=0
  grep -Eq -- "$expect" <<<"$out" || ok=0
  case "$device" in
    shut) [ "$(cat "$S/shutdown" 2>/dev/null)" = "$UDID" ] || ok=0 ;;
    kept) [ ! -f "$S/shutdown" ] || ok=0 ;;
  esac
  if [ "$ok" -eq 1 ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL  $name (exit $status, wanted $want; device $device)"
    echo "$out" | sed 's/^/      /'
  fi
}

# A booted device, up for ETIME, with one usage-log line per "command:seconds ago".
setup() {  # etime, command:age...
  rm -rf "$S"/* "$DEV"
  echo "$1" > "$S/etime"
  touch "$S/booted"
  shift
  local c now
  now=$(date +%s)
  for c in "$@"; do
    printf '%s\t%s\ttree\t-\t%s\t-\t0\t10\tok\t\n' "-" $((now - ${c#*:})) "${c%%:*}" >> "$LOG"
  done
}
lease() {  # tree, seconds from now
  printf 'tree=%s\nexpires=%s\nkind=claim\nreason=app tests\nsession=-\n' "$1" $(($(date +%s) + $2)) \
    > "$S/ios-sim.lease"
}

setup 03:00:00 run:10800
check "idle 3 h: shut down" 0 "^Shut down: device-tools \(booted 3 h ago, last used 3 h ago\)" shut
grep -q $'\tidle-shutdown\t-\t0\t[0-9]*\tok\t' "$LOG" ||
  { failed=$((failed + 1)); echo "FAIL  the usage log has no idle-shutdown line"; }
rm -f "$S/shutdown"
check "not booted: nothing to do" 0 "^Nothing to do: device-tools is not booted" kept

setup 03:00:00 run:10800
check "dry run" 0 "^Would shut down: device-tools" kept --dry-run

setup 03:00:00 run:10800
mkdir "$S/ios-sim.lock"
echo "me@mac pid=1 tree=x" > "$S/ios-sim.lock/owner"
check "lock held: kept" 0 "^Kept: the simulator is running a call \(me@mac" kept
[ -d "$S/ios-sim.lock" ] || { failed=$((failed + 1)); echo "FAIL  someone else's lock was removed"; }

setup 03:00:00 run:10800
lease "$WORK/other-tree" 600
check "another tree's claim: kept" 0 "^Kept: held by $WORK/other-tree \(app tests\)" kept
lease "$ROOT_HOLDER" 600
check "this holder's own lease: kept" 0 "^Kept: held by $ROOT_HOLDER" kept
lease "$WORK/other-tree" -60
check "an expired lease: shut down" 0 "^Shut down" shut
setup 03:00:00 run:10800
lease "$WORK/gone-tree" 600
check "a lease whose tree is gone: shut down, as who says free" 0 "^Shut down" shut

setup 03:00:00 run:1200
check "used 20 min ago: kept" 0 "^Kept: last used 20 min ago" kept
for c in boot screenshot openurl install claim; do
  setup 03:00:00 run:10800 "$c:600"
  check "$c 10 min ago: kept" 0 "^Kept: last used 10 min ago" kept
done

setup 03:00:00 run:10800 "ui:600"
check "ui 10 min ago: kept" 0 "^Kept: last used 10 min ago" kept

setup 03:00:00 run:10800 who:60 release-session:60 release:60 stats:60 idle-shutdown:60
check "who, release and the hooks do not count as use" 0 "^Shut down" shut

setup 20:00 run:10800
check "booted 20 min ago: kept" 0 "^Kept: device-tools booted 20 min ago" kept
setup 2-01:00:00
check "booted 2 days ago, no log: shut down" 0 "^Shut down: device-tools \(booted 49 h ago, no use in the log\)" shut

setup 03:00:00 run:10800
touch "$S/xcodebuild"
check "xcodebuild running: kept" 0 "^Kept: xcodebuild is running" kept
setup 03:00:00 run:10800
touch "$S/pgrep-error"
check "pgrep fails: kept" 0 "^Kept: pgrep could not check for xcodebuild \(exit 3\)" kept

setup 03:00:00 run:10800
touch "$S/shutdown-fails"
check "shutdown fails: exit 1" 1 "could not shut down device-tools" kept
[ ! -d "$S/ios-sim.lock" ] || { failed=$((failed + 1)); echo "FAIL  a failed shutdown left the lock"; }

setup 03:00:00 run:5400
check "a 60 minute limit: shut down" 0 "^Shut down" shut 60
setup 03:00:00 run:5400
check "a 120 minute limit: kept" 0 "^Kept: last used 90 min ago" kept 120
setup 03:00:00 run:1740
check "default 30 minutes, used 29 min ago: kept" 0 "^Kept: last used 29 min ago" kept
setup 03:00:00 run:1860
check "default 30 minutes, used 31 min ago: shut down" 0 "^Shut down: device-tools \(booted 3 h ago, last used 31 min ago\)" shut

setup 03:00:00 run:10800
check "minutes must be a number" 2 "usage" kept soon
check "minutes must be 1 or more" 2 "usage" kept 0
check "minutes given twice" 2 "usage" kept 1 2
check "the flag given twice" 2 "usage" kept --dry-run --dry-run
check "more than a day" 2 "usage" kept 1441
setup 12:00:00 run:540
check "010 is ten minutes, not octal eight" 0 "^Kept: last used 9 min ago" kept 010
[ ! -d "$S/ios-sim.lock" ] || { failed=$((failed + 1)); echo "FAIL  the lock was left behind"; }

# --- The poster cache prune (#546) ---------------------------------------------------

# A store for device $1 with $2 snapshot caches, a chosen wallpaper and the store's sqlite.
STORE_REL="data/Library/Application Support/PRBPosterExtensionDataStore"
store() {  # udid, caches
  local base="$DEV/$1/$STORE_REL/61" i v
  mkdir -p "$base"
  echo db > "$base/PBFPosterExtensionDataStore.sqlite3"
  for i in $(seq 1 "$2"); do
    v="$base/Extensions/com.apple.MercuryPoster/descriptors/D$i/versions/1"
    mkdir -p "$v/contents" "$v/scratch/SnapshotCache.cachedb/PosterSnapshotCache.bundle/SnapshotBundles/B/Snapshot.pks"
    echo wallpaper > "$v/contents/userInfo"
    echo db > "$v/scratch/SnapshotCache.cachedb/PosterSnapshotCache.bundle/cache.db"
    head -c 4096 /dev/zero > "$v/scratch/SnapshotCache.cachedb/PosterSnapshotCache.bundle/SnapshotBundles/B/Snapshot.pks/a.atx"
  done
}
caches() {  # udid: how many snapshot caches are left
  find "$DEV/$1/$STORE_REL" -name SnapshotCache.cachedb 2>/dev/null | grep -c . || true
}
kept_wallpaper() {  # udid: the chosen wallpapers and the sqlite are all still there
  [ -f "$DEV/$1/$STORE_REL/61/PBFPosterExtensionDataStore.sqlite3" ] &&
    [ "$(find "$DEV/$1/$STORE_REL" -name userInfo | grep -c .)" -gt 0 ]
}
none() { ! "$@"; }
expect() {  # name, condition...
  local name=$1
  shift
  if "$@"; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL  $name"; fi
}
down() {  # a shut-down device
  rm -rf "$S"/* "$DEV"
  echo 03:00:00 > "$S/etime"
}

setup 03:00:00 run:10800
store "$UDID" 3
store "$OTHER" 2
check "idle 3 h: shut down, then the cache goes" 0 "^Poster cache: freed [0-9]+ MB in 3 folders" shut
expect "  no snapshot cache is left" [ "$(caches "$UDID")" = 0 ]
expect "  the chosen wallpaper and the sqlite stay" kept_wallpaper "$UDID"
expect "  another device's cache stays" [ "$(caches "$OTHER")" = 2 ]

down
store "$UDID" 2
check "not booted: the cache goes" 0 "^Poster cache: freed [0-9]+ MB in 2 folders" kept
expect "  no snapshot cache is left" [ "$(caches "$UDID")" = 0 ]
expect "  the chosen wallpaper stays" kept_wallpaper "$UDID"
check "not booted, nothing left: nothing to free" 0 "^Poster cache: nothing to free" kept

down
check "not booted, no store: none" 0 "^Poster cache: none" kept

down
store "$UDID" 2
check "dry run: counts, deletes nothing" 0 "^Poster cache: would free [0-9]+ MB in 2 folders" kept --dry-run
expect "  both caches stay" [ "$(caches "$UDID")" = 2 ]

down
store "$UDID" 2
touch "$S/xcodebuild"
check "xcodebuild running: the cache stays" 0 "^Poster cache: kept, xcodebuild" kept
expect "  both caches stay" [ "$(caches "$UDID")" = 2 ]

down
store "$UDID" 2
touch "$S/pgrep-error"
check "pgrep fails: the cache stays" 0 "^Poster cache: kept, xcodebuild" kept
expect "  both caches stay" [ "$(caches "$UDID")" = 2 ]

down
store "$UDID" 2
touch "$S/lingering"
check "Shutdown but launchd_sim still runs: the cache stays" 0 "^Poster cache: kept, the device is still running" kept
expect "  both caches stay" [ "$(caches "$UDID")" = 2 ]

down
store "$UDID" 2
lease "$WORK/other-tree" 600
check "a live claim: the cache stays" 0 "^Kept: held by" kept
expect "  both caches stay" [ "$(caches "$UDID")" = 2 ]

down
store "$UDID" 2
mkdir "$S/ios-sim.lock"
check "lock held: the cache stays" 0 "^Kept: the simulator is running a call" kept
expect "  both caches stay" [ "$(caches "$UDID")" = 2 ]

setup 03:00:00 run:1200
store "$UDID" 2
check "booted and in use: the cache stays" 0 "^Kept: last used 20 min ago" kept
expect "  both caches stay" [ "$(caches "$UDID")" = 2 ]

down
store "$UDID" 2
echo extra > "$DEV/$UDID/$STORE_REL/61/Extensions/com.apple.MercuryPoster/descriptors/D1/versions/1/scratch/SnapshotCache.cachedb/extra"
check "an unknown layout stays, with a warning" 1 "^WARNING: 1 poster cache folders were not recognised" kept
expect "  the unknown one stays, the known one goes" [ "$(caches "$UDID")" = 1 ]

down
store "$UDID" 1
mkdir -p "$DEV/$UDID/$STORE_REL/61/Extensions/com.apple.ClockPoster/descriptors/E/versions/1/scratch/SnapshotCache.cachedb"
check "an empty cache folder is no warning" 0 "^Poster cache: freed [0-9]+ MB in 1 folders" kept
expect "  the empty one stays" [ "$(caches "$UDID")" = 1 ]

down
store "$UDID" 1
mkdir -p "$WORK/outside/PosterSnapshotCache.bundle"
echo db > "$WORK/outside/PosterSnapshotCache.bundle/cache.db"
ln -s "$WORK/outside" "$DEV/$UDID/$STORE_REL/61/Extensions/com.apple.MercuryPoster/descriptors/D1/versions/1/scratch/linked"
rm -rf "$DEV/$UDID/$STORE_REL/61/Extensions/com.apple.MercuryPoster/descriptors/D1/versions/1/scratch/SnapshotCache.cachedb"
ln -s "$WORK/outside" "$DEV/$UDID/$STORE_REL/61/Extensions/com.apple.MercuryPoster/descriptors/D1/versions/1/scratch/SnapshotCache.cachedb"
check "a linked cache folder is not followed" 0 "^Poster cache: nothing to free" kept
expect "  the link's target stays" [ -f "$WORK/outside/PosterSnapshotCache.bundle/cache.db" ]

down
store "$UDID" 2
export SIM_POSTER_WARN_KB=0
check "still too big after the prune: warning" 1 "^WARNING: the poster store is still" kept
unset SIM_POSTER_WARN_KB
[ ! -d "$S/ios-sim.lock" ] || { failed=$((failed + 1)); echo "FAIL  the lock was left after the prune"; }

# --- The usage log -------------------------------------------------
setup 03:00:00 run:10800
store "$UDID" 2
export SIM_POSTER_WARN_KB=0
check "a failed prune" 1 "^WARNING: the poster store is still" shut
unset SIM_POSTER_WARN_KB
line=$(grep $'\tidle-shutdown\t' "$LOG" | tail -1)
expect "  is logged with the fields in place" [ "$(cut -f5 <<<"$line")/$(cut -f9 <<<"$line")" = idle-shutdown/fail ]
expect "  as holder sim-idle" [ "$(cut -f3 <<<"$line")" = sim-idle ]
expect "  with reason exit-1" [ "$(cut -f11 <<<"$line")" = exit-1 ]

setup 03:00:00 run:10800
printf 'tree=%s\nexpires=%s\nkind=claim\nreason=forgotten\nsession=s5\nsince=%s\n' \
  "$WORK/other-tree" $(($(date +%s) - 60)) $(($(date +%s) - 660)) > "$S/ios-sim.lease"
check "dry run with an expired lease" 0 "^Would shut down" kept --dry-run
expect "  leaves it" [ -f "$S/ios-sim.lease" ]
expect "  and logs no expiry" none grep -q lease-expired "$LOG"
check "an expired lease" 0 "^Shut down" shut
line=$(grep $'\tlease-expired\t' "$LOG")
expect "  is logged once" [ "$(grep -c . <<<"$line")" = 1 ]
expect "  for its holder and session" [ "$(cut -f3,4 <<<"$line")" = "other-tree"$'\t'"s5" ]
expect "  with how long it was held, to its expiry" [ "$(cut -f13 <<<"$line")" = held:600 ]
expect "  and its reason" grep -q "kind=claim reason=forgotten" <<<"$(cut -f10 <<<"$line")"
expect "  and it is removed" [ ! -f "$S/ios-sim.lease" ]

# --- Safari stops when a lease ran out with no release -----------------------
setup 03:00:00 run:1200
lease "$WORK/other-tree" -60
check "a lease that ran out, on a device in use: kept" 0 "^Kept: last used 20 min ago" kept
expect "  but Safari stops" [ "$(cat "$S/terminated" 2>/dev/null)" = "$UDID com.apple.mobilesafari" ]
setup 03:00:00 run:1200
lease "$WORK/other-tree" 600
check "a live lease: kept" 0 "^Kept: held by" kept
expect "  and Safari keeps running" [ ! -f "$S/terminated" ]
setup 03:00:00 run:1200
check "no lease: kept" 0 "^Kept: last used 20 min ago" kept
expect "  and Safari keeps running" [ ! -f "$S/terminated" ]
setup 03:00:00 run:1200
lease "$WORK/other-tree" -60
check "dry run with a lease that ran out" 0 "^Kept: last used 20 min ago" kept --dry-run
expect "  stops nothing" [ ! -f "$S/terminated" ]
down
lease "$WORK/other-tree" -60
check "a lease that ran out on a device that is down" 0 "^Nothing to do" kept
expect "  calls no terminate" [ ! -f "$S/terminate-calls" ]
# A stop left pending when the lease's own holder noticed its expiry (sim-check.sh).
pending() { printf 'tree=%s\nsession=s5\n' "$WORK/other-tree" > "$S/sim-safari.pending"; }
setup 03:00:00 run:1200
pending
check "a pending Safari stop, on a device in use: kept" 0 "^Kept: last used 20 min ago" kept
expect "  but Safari stops" [ "$(cat "$S/terminated" 2>/dev/null)" = "$UDID com.apple.mobilesafari" ]
expect "  and the stop is cleared" [ ! -f "$S/sim-safari.pending" ]
setup 03:00:00 run:1200
pending
lease "$WORK/other-tree" 600
check "a pending stop under a live lease: kept" 0 "^Kept: held by" kept
expect "  Safari keeps running" [ ! -f "$S/terminate-calls" ]
expect "  and the stop stays pending" [ -f "$S/sim-safari.pending" ]
setup 03:00:00 run:1200
pending
check "a pending stop, dry run" 0 "^Kept: last used 20 min ago" kept --dry-run
expect "  stops nothing" [ ! -f "$S/terminate-calls" ]
expect "  and keeps it pending" [ -f "$S/sim-safari.pending" ]

echo "sim-idle-check: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
