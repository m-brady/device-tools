# The half of bin/emu that runs on the device's Mac. emu pipes this file to bash there on
# every call, so nothing is installed and it is always the caller's version. Not for running
# by hand.
#
#   bash -s -- <name> <protected apps> <emulator|phone> <owner> <command> [args...]
#
# The owner is the caller's Mac and worktree. The emulator lives in ~/<name>-emulator, and has
# its own AVD name, port and adb server, so another emulator on the same Mac is never touched.
# The phone has only its lock and lease, in ~/<name>-phone.
set -euo pipefail

NAME=$1 PROTECTED=$2 TARGET=$3
shift 3
BASE="$HOME/$NAME-$TARGET"
AVD=$NAME
PORT=5640
SERIAL="emulator-$PORT"
if [ "$TARGET" = phone ]; then
  # This Mac's own tools and adb server, which already holds the USB connection.
  for sdk in "${ANDROID_HOME:-}" "$HOME/Library/Android/sdk" \
    /opt/homebrew/share/android-commandlinetools "$HOME/$NAME-emulator/sdk"; do
    [ ! -x "$sdk/platform-tools/adb" ] || break
  done
  export ANDROID_HOME="$sdk"
else
  export ANDROID_HOME="$BASE/sdk" ANDROID_SDK_ROOT="$BASE/sdk"
  export ANDROID_USER_HOME="$BASE/home" ANDROID_AVD_HOME="$BASE/avd"
  export ANDROID_ADB_SERVER_PORT=5038
fi
ADB="$ANDROID_HOME/platform-tools/adb"
LEASE="$BASE/lease"
QUEUE="$BASE/queue"
AUTO_LEASE_SECONDS=600
MAX_CLAIM_MINUTES=180
IDLE_STOP_SECONDS=7200
# A waiter calls every 10 s. One that has not called for this long is gone.
TICKET_SECONDS=60

# Pinned: archive, SHA-1 from Google's repository XML, folder it unpacks to, its parent.
# The emulator and its image are for this Mac's own processor. sysctl knows it even under
# Rosetta, where uname says x86_64.
REPO=https://dl.google.com/android/repository
if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then
  ABI=arm64-v8a CPU=arm64
  EMULATOR_ZIP="emulator-darwin_aarch64-16970787.zip 3ec739595d44092e835f006d806dd380bc8d6dd7"
  IMAGE_ZIP="arm64-v8a-37.0_r06.zip f94cb780748169b5944b7c2e5c0693e5077ec8c4"
else
  ABI=x86_64 CPU=x86_64
  EMULATOR_ZIP="emulator-darwin_x64-16970787.zip 8845fc2dd60325425e3013dd0ed2c50e0beb68c0"
  IMAGE_ZIP="x86_64-37.0_r06.zip 8842a57a6b146423debb46c1496a9c0986aa1b9e"
fi
PACKAGES="
$REPO/platform-tools_r37.0.3-darwin.zip d48920e2650321710b4d15d3acd9e277d59cd55b platform-tools .
$REPO/$EMULATOR_ZIP emulator .
$REPO/sys-img/android/$IMAGE_ZIP $ABI system-images/android-37.0/default
"

die() { echo "ERROR: $1" >&2; exit "${2:-1}"; }

# --- Lock and lease ----------------------------------------------------------------------
# The lock covers one call and goes when the call ends, however it ends. The lease covers
# the time between calls. Anything left running must close fd 9, or it keeps the lock.

lock() {
  exec 9>"$BASE/lock"
  /usr/bin/lockf -s -t "${EMU_LOCK_WAIT:-30}" 9 \
    || die "the $TARGET is busy with another call. Retry in a moment." "${LOCK_EXIT:-1}"
}

# Sets L_OWNER, L_EXPIRES and L_REASON. Fails when no lease is live.
lease_read() {
  L_OWNER="" L_EXPIRES=0 L_REASON=""
  [ -f "$LEASE" ] || return 1
  { read -r L_EXPIRES; read -r L_OWNER; read -r L_REASON; } 2>/dev/null < "$LEASE" || return 1
  [ "$L_EXPIRES" -gt "$(date +%s)" ]
}

lease_write() {
  printf '%s\n%s\n%s\n' "$1" "$OWNER" "$2" > "$LEASE.new"
  mv -f "$LEASE.new" "$LEASE"
}

lease_describe() {
  echo "$L_OWNER ($L_REASON), $(((L_EXPIRES - $(date +%s) + 59) / 60)) min left"
}

# The tickets of those who wait with `claim --wait`, first come first. Each is a file named
# <arrival>-<id>, with the owner and the reason, and its waiter touches it at every call.
tickets() { in_queue -name '[0-9]*' -mtime "-${TICKET_SECONDS}s" | sort; }

# find fails when a file goes while it looks, as tickets do without the lock.
in_queue() { /usr/bin/find "$QUEUE" -type f "$@" 2>/dev/null || true; }

# Refuses when another worktree holds the device, or is next in line for a free one. Keeps
# this worktree's lease alive.
guard() {
  local first owner want flag="" advice
  [ "$TARGET" != phone ] || flag="--phone "
  advice="Do not work around it. Wait in line, as a background command:
  emu ${flag}claim --wait <minutes> \"<reason>\""
  if ! lease_read; then
    first=$(tickets | sed -n 1p)
    # A ticket can go between the two reads: its waiter has the lease now, or gave up.
    [ -n "$first" ] && owner=$(sed -n 1p "$first" 2>/dev/null) || return 0
    [ "$owner" = "$OWNER" ] \
      || die "another worktree is next in line for the $TARGET: $owner ($(sed -n 2p "$first" 2>/dev/null))
$advice" 3
    return 0
  fi
  [ "$L_OWNER" = "$OWNER" ] || die "another worktree holds the $TARGET: $(lease_describe)
$advice" 3
  want=$(($(date +%s) + AUTO_LEASE_SECONDS))
  [ "$L_EXPIRES" -ge "$want" ] || lease_write "$want" "$L_REASON"
}

# --- Device --------------------------------------------------------------------------------

# A call that outlives its caller, such as a `logcat` after Ctrl-C, would hold the lock for
# good, so each one ends after two minutes, or ADB_LIMIT seconds. macOS has no `timeout`.
adb() { /usr/bin/perl -e 'alarm shift; exec @ARGV' "${ADB_LIMIT:-120}" "$ADB" -s "$SERIAL" "$@" 9>&-; }

# The emulator's serial is only a port number, so ask it its AVD name before every command.
# The phone is the one device on USB that allows debugging.
is_ours() {
  if [ "$TARGET" = phone ]; then
    SERIAL=$("$ADB" devices -l 9>&- | awk '$2 == "device" && / usb:/ { print $1 }')
    [ "$(wc -w <<< "$SERIAL")" -eq 1 ]
  else
    [ "$(adb emu avd name 2>/dev/null | head -1 | tr -d '\r')" = "$AVD" ]
  fi
}

# Every command that touches the device starts here.
device() {
  [ -x "$ADB" ] || [ "$TARGET" != phone ] || die "no adb on this Mac. Install the Android SDK, or run: emu setup"
  lock
  # Before the lease, so that calls to a phone that is not there do not keep it held.
  [ "$TARGET" != phone ] || is_ours || no_phone
  guard
  [ "$TARGET" = phone ] || is_ours || die "the emulator is not running. Run: emu boot"
  touch "$BASE/used"
}

# Says why adb has no phone. macOS knows what is plugged in also when adb does not.
no_phone() {
  local listed usb why
  listed=$("$ADB" devices -l 9>&- | grep -v '^List of devices' | grep . || true)
  if [ -n "$listed" ]; then
    why="adb lists:
$listed"
  else
    usb=$(ioreg -r -c IOUSBHostInterface -l -w0 9>&- 2>/dev/null || true)
    case "$usb" in
      *'"bInterfaceSubClass" = 66'*) why="One is plugged in and offers debugging, but adb lost it. Ask its owner to unplug it and plug it back in." ;;
      *'"bInterfaceClass" = 6'$'\n'*) why="Something on USB shares files but offers no debugging. If it is the phone, ask its owner to turn on USB debugging, in Developer options." ;;
      *) why="This Mac sees no phone that shares data over USB. Ask its owner to plug it in, with USB debugging on." ;;
    esac
  fi
  die "need one phone on this Mac's USB that allows debugging. $why"
}

# For the commands that need the app on screen. Behind the lock screen a tap would go nowhere.
screen() {
  device
  [ "$TARGET" = phone ] || return 0
  ! is_awake || return 0
  # An asleep phone says its keyguard is showing even when it has no screen lock.
  [ "$(adb shell locksettings get-disabled | tr -d '\r')" = true ] \
    || die "the phone is locked or asleep. Ask its owner to unlock it."
  adb shell input keyevent KEYCODE_WAKEUP
  for _ in 1 2 3 4 5; do
    ! is_awake || return 0
    sleep 1
  done
  die "the phone is asleep and did not wake. Ask its owner to look at it."
}

# Whether the phone's screen is on, with no lock screen over it.
is_awake() {
  case "$(adb shell 'dumpsys power | grep mWakefulness=; dumpsys window | grep isKeyguardShowing=')" in
    *mWakefulness=Awake*isKeyguardShowing=false*) ;;
    *) return 1 ;;
  esac
}

cmd_setup() {
  local url sum dir parent zip
  lock
  guard
  ! is_ours || die "the emulator is running. Run: emu stop"
  mkdir -p "$BASE/home" "$BASE/avd/$AVD.avd" "$BASE/zips"
  while read -r url sum dir parent; do
    [ -n "$url" ] || continue
    if [ "$(cat "$ANDROID_HOME/$parent/$dir/.$NAME-sha1" 2>/dev/null)" = "$sum" ]; then
      echo "Have ${url##*/}"
      continue
    fi
    zip="$BASE/zips/${url##*/}"
    echo "Downloading ${url##*/}"
    curl -fsS --retry 3 -o "$zip" "$url"
    echo "$sum  $zip" | shasum -c - >/dev/null || die "checksum mismatch: $zip"
    mkdir -p "$ANDROID_HOME/$parent"
    # A changed pin replaces the old copy.
    rm -rf "${ANDROID_HOME:?}/$parent/$dir"
    unzip -q "$zip" -d "$ANDROID_HOME/$parent"
    echo "$sum" > "$ANDROID_HOME/$parent/$dir/.$NAME-sha1"
    rm -f "$zip"
  done <<< "$PACKAGES"
  cat > "$BASE/avd/$AVD.ini" <<INI
avd.ini.encoding=UTF-8
path=$BASE/avd/$AVD.avd
target=android-37.0
INI
  # A Pixel-sized phone: 411 by 914 dp.
  cat > "$BASE/avd/$AVD.avd/config.ini" <<INI
AvdId = $AVD
PlayStore.enabled = false
abi.type = $ABI
hw.cpu.arch = $CPU
hw.cpu.ncore = 4
hw.ramSize = 3072
hw.lcd.width = 1080
hw.lcd.height = 2400
hw.lcd.density = 420
hw.keyboard = yes
hw.mainKeys = no
hw.gpu.enabled = yes
hw.gpu.mode = auto
disk.dataPartition.size = 6442450944
image.sysdir.1 = system-images/android-37.0/default/$ABI/
tag.id = default
INI
  echo "Ready: $BASE ($(du -sh "$BASE" | cut -f1 | tr -d ' '))"
}

# Starts it and waits for Android, which takes about 30 s. Fails when it crashes, or after
# 90 s.
start_emulator() {
  local start=$SECONDS
  # Without a window the emulator picks software graphics, which took 2 GB more memory and
  # most of an Intel MacBook Pro's CPU.
  nohup "$ANDROID_HOME/emulator/emulator" -avd "$AVD" -port "$PORT" -no-window -gpu host \
    -no-audio -no-boot-anim -no-snapshot -no-metrics > "$BASE/emulator.log" 2>&1 \
    < /dev/null 9>&- &
  EMULATOR_PID=$!
  until [ "$(ADB_LIMIT=10 adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; do
    kill -0 "$EMULATOR_PID" 2>/dev/null || return 1
    [ $((SECONDS - start)) -lt 90 ] || return 1
    sleep 2
  done
}

# The process outlives its port by a moment, and a new one must not share its disk. One that
# ignores the polite request for 15 s is killed.
kill_emulator() {
  local i ours="qemu-system.*-avd $AVD -port $PORT "
  ADB_LIMIT=10 adb emu kill > /dev/null 2>&1 || true
  for i in $(seq 30); do
    pgrep -f "$ours" > /dev/null || return 0
    [ "$i" -ne 15 ] || pkill -9 -f "$ours" || true
    sleep 1
  done
  die "the emulator did not stop"
}

cmd_boot() {
  [ -x "$ANDROID_HOME/emulator/emulator" ] || die "no emulator here. Run: emu setup"
  lock
  guard
  touch "$BASE/used"
  if is_ours; then echo "Already running: $AVD on $SERIAL"; return; fi
  if nc -z localhost "$PORT" 2>/dev/null; then
    die "port $PORT belongs to something else on this Mac"
  fi
  local start=$SECONDS try=1
  # On 2026-12-12 a few of about 80 starts failed: most crashed within seconds, in the
  # emulator's own x86 code ("ins_len != decode.len"), and one hung. Failures came in runs,
  # then the same disk started fine. Fewer cores made no difference.
  until start_emulator; do
    cp "$BASE/emulator.log" "$BASE/emulator-failed.log"
    kill_emulator
    [ "$try" -lt 6 ] || die "no boot in $try tries. Log: $BASE/emulator.log"
    try=$((try + 1))
    echo "The emulator failed to start. Try $try of 6." >&2
  done
  is_ours || die "$SERIAL is not $AVD"
  # A real phone shows its keyboard; by default an emulator hides it.
  adb shell settings put secure show_ime_with_hard_keyboard 1
  # Handwriting takes the first tap on a text field and covers it with a tutorial.
  adb shell settings put secure stylus_handwriting_enabled 0
  # As on a new phone. Without it Back has no preview, and three buttons take the bottom edge.
  adb shell cmd overlay enable-exclusive --category com.android.internal.systemui.navbar.gestural
  nohup bash -c "$(declare -f lease_read idle_watch); BASE='$BASE' LEASE='$LEASE' IDLE=$IDLE_STOP_SECONDS idle_watch $EMULATOR_PID" \
    > /dev/null 2>&1 < /dev/null 9>&- &
  echo "Booted $AVD on $SERIAL in $((SECONDS - start)) s"
}

# A forgotten emulator gives its memory back.
idle_watch() {
  local pid=$1
  while sleep 300 && kill -0 "$pid" 2>/dev/null; do
    lease_read && continue
    [ $(($(date +%s) - $(/usr/bin/stat -f %m "$BASE/used"))) -ge "$IDLE" ] || continue
    kill "$pid"
    return
  done
}

cmd_stop() {
  lock
  guard
  is_ours || { echo "Not running."; return; }
  # The kill is a power cut: without this, an app installed seconds before is gone.
  adb shell sync || true
  kill_emulator
  rm -f "$LEASE"
  echo "Stopped."
}

cmd_who() {
  if lease_read; then echo "held by $(lease_describe)"; else echo "free"; fi
  if is_ours; then echo "running"; else echo "not running"; fi
}

claim_usage() {
  local minutes=${1:-}
  case "$minutes" in '' | *[!0-9]*) minutes=0 ;; esac
  if [ $# -ne 2 ] || [ "$minutes" -lt 1 ] || [ "$minutes" -gt "$MAX_CLAIM_MINUTES" ] || [ -z "$2" ]; then
    die "usage: emu claim [--wait] <minutes, 1 to $MAX_CLAIM_MINUTES> \"<reason>\"" 2
  fi
}

cmd_claim() {
  local minutes=${1:-} reason=${2:-} want
  claim_usage "$@"
  # The emulator can be claimed before it boots. A phone that is not there cannot be used.
  if [ "$TARGET" = phone ]; then device; else lock; guard; fi
  want=$(($(date +%s) + 10#$minutes * 60))  # Decimal, so 010 is ten and not octal.
  # A second claim never shortens the first.
  if lease_read && [ "$L_EXPIRES" -gt "$want" ]; then want=$L_EXPIRES; fi
  lease_write "$want" "$(printf '%s' "$reason" | tr '\n' ' ')"
  lease_read
  echo "Claimed: $(lease_describe)"
}

# One try of `claim --wait`, which emu repeats while this exits 3. The id is the waiter's own.
cmd_wait() {
  local id=$1 ticket place
  shift
  claim_usage "$@"
  mkdir -p "$QUEUE"
  in_queue -mmin +60 -delete
  ticket=$(in_queue -name "[0-9]*-$id" | sed -n 1p)
  if [ -n "$ticket" ]; then
    touch -c "$ticket"  # Never an empty one in place of one that just went: it would have no owner.
  else
    ticket="$QUEUE/$(date +%s)-$id"
    printf '%s\n%s\n' "$OWNER" "$(printf '%s' "$2" | tr '\n' ' ')" > "$QUEUE/.$id"
    mv "$QUEUE/.$id" "$ticket"
  fi
  # Looks before it takes the lock, so that waiters do not hold up the holder's own calls.
  if lease_read && [ "$L_OWNER" != "$OWNER" ]; then
    place=$(tickets | grep -nFx "$ticket" | cut -d: -f1 || true)
    echo "Waiting for the $TARGET, number $place in line. Held by $(lease_describe)"
    exit 3
  fi
  # A busy lock is one more reason to wait.
  EMU_LOCK_WAIT=5 LOCK_EXIT=3
  cmd_claim "$@"
  rm -f "$ticket"
}

cmd_leave() { in_queue -name "*$1" -delete; }

cmd_release() {
  lock
  # With no lease there is nothing to refuse, whoever is next in line.
  ! lease_read || guard
  rm -f "$LEASE"
  echo "Released."
}

# emu checks before it uploads a build, so a refusal comes early.
cmd_check() { screen; }

# An install claims the emulator, so a check that starts with one needs nothing else. A
# failed install gives back a lease it took.
cmd_install() {
  local had=1 status=0
  UPLOAD="$BASE/$1"  # Global, so the trap still sees it after the function ends.
  trap 'rm -f "$UPLOAD"' EXIT
  device
  # An upload cut off halfway never reaches the trap.
  find "$BASE" -maxdepth 1 -name 'upload-*.apk' -mmin +60 -delete
  lease_read || { had=0; lease_write "$(($(date +%s) + AUTO_LEASE_SECONDS))" "installed a build"; }
  adb install -r -t "$UPLOAD" || status=$?
  [ "$status" -eq 0 ] || [ "$had" -eq 1 ] || rm -f "$LEASE"
  return "$status"
}

# The file is in a folder of its own under its own name, so a push to a folder keeps the name.
cmd_push() {
  local status=0
  UPLOAD="$BASE/$1"  # Global, as in cmd_install.
  trap 'rm -rf "$UPLOAD"' EXIT
  device
  # An upload cut off halfway never reaches the trap.
  find "$BASE" -maxdepth 1 -type d -name 'upload-*' -mmin +60 -exec rm -rf {} +
  adb push "$UPLOAD/$2" "$3" || status=$?
  return "$status"
}

cmd_launch() {
  local out
  screen
  adb shell am force-stop "$1"
  # `am start` can fail and still exit 0.
  out=$(adb shell am start -W -n "$2" 2>&1) || true
  case "$out" in *"Status: ok"*) ;; *) die "the app did not start: $out" ;; esac
  grep -E '^(LaunchState|TotalTime)' <<< "$out"
}

# The screen for ui.py: sizes, whether the keyboard covers the lower half, then the tree.
cmd_dump() {
  local xml
  screen
  # uiautomator waits for the screen to settle, and gives up on one that is still moving.
  for _ in 1 2 3; do
    xml=$(adb exec-out uiautomator dump /dev/tty 2>/dev/null) || true
    case "$xml" in *"</hierarchy>"*) break ;; esac
    sleep 1
  done
  case "$xml" in *"</hierarchy>"*) ;; *) die "could not read the screen: $xml" ;; esac
  adb shell 'wm size; wm density; dumpsys input_method | grep -o "mInputShown=true"; true' | tr -d '\r'
  printf '%s\n' "$xml"
}

cmd_input() { screen; adb shell input "$@"; }

# A tap at X,Y in dp. It never reads the screen, so it works on one that keeps moving.
cmd_tap_at() {
  local point
  [[ "$1" =~ ^[0-9.]+,[0-9.]+$ ]] || die "usage: emu tap --at X,Y" 2
  screen
  # An override line, when there is one, comes last and wins.
  point=$(adb shell wm density | tr -d '\r' \
    | awk -v at="$1" '{ d = $NF / 160 } END { split(at, p, ","); printf "%d %d", p[1] * d, p[2] * d }')
  adb shell "input tap $point"
  echo "Tapped $1"
}

cmd_screenshot() { device; adb exec-out screencap -p; }

# A phone can hold real data, so a command that names an app in android_protected and also
# uninstalls, clears or deletes is refused there. It stops mistakes; it is not a sandbox.
# Another app id, for a test build, is fine.
cmd_adb() {
  local app words=" $* " edge='[^A-Za-z0-9_.]'
  # They would aim the call at a device whose lock and lease were not checked.
  case "${1:-}" in
    -s* | -d | -e | -t* | -H* | -P* | -L* | -a) die "emu picks the device: leave out adb's $1" 2 ;;
  esac
  if [ "$TARGET" = phone ] && [[ "$words" =~ [^A-Za-z0-9_](uninstall|clear|rm|rmdir|unlink)[^A-Za-z0-9_] ]]; then
    for app in $PROTECTED; do
      if [[ "$words" =~ $edge${app//./\\.}($edge|$) ]]; then
        die "this deletes the data of $app on a real phone. Use the emulator, or ask the phone's owner to do it." 2
      fi
    done
  fi
  device
  [ -z "${EMU_CWD:-}" ] || cd "$EMU_CWD"
  adb "$@"
}

main() {
  OWNER=$1
  local command=$2
  shift 2
  mkdir -p "$BASE"
  "cmd_$command" "$@"
}

# adb reads stdin, which is this script.
main "$@" < /dev/null
