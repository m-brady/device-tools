#!/bin/bash
# Tests bin/emu and android/host.sh with no emulator, no phone and no network. Fake adb, ssh,
# curl, emulator and the rest stand in, under a fake home. Safe on any Mac, at any time:
#   bash tests/emu-check.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/emu-check.XXXXXX")
PY=$(python3 -c 'import sys; print(sys.executable)')
export S="$WORK/state" HOME="$WORK/home"
unset ANDROID_HOME EMU_HOST EMU_NAME EMU_HOLDER EMU_PROTECTED EMU_CONFIG JAVA_HOME
mkdir -p "$S" "$WORK/bin" "$HOME/.config/device-tools" "$HOME/Library/Android/sdk/platform-tools"
trap 'touch "$S/quit"; rm -rf "$WORK"' EXIT
CONF="$HOME/.config/device-tools/config"

fake() { cat > "$WORK/bin/$1"; chmod +x "$WORK/bin/$1"; }
ln -s "$PY" "$WORK/bin/python3"
# The remote Mac is a second fake home on this one.
fake ssh <<'SH2'
#!/bin/bash
while [ $# -gt 0 ]; do case $1 in -n) shift ;; -o) shift 2 ;; *) break ;; esac; done
echo "$1" >> "$S/ssh.log"
[ "$1" = "$(cat "$S/host-up" 2>/dev/null)" ] || exit 255
shift
mkdir -p "$S/far"; cd "$S/far" && unset EMU_CWD && HOME="$S/far" /bin/zsh -fc "$*"  # The login shell on macOS.
SH2
fake curl <<'SH2'
#!/bin/bash
while [ $# -gt 1 ]; do [ "$1" != -o ] || out=$2; shift; done
echo "${1##*/}" >> "$S/curl.log"
echo "zip of ${1##*/}" > "$out"
SH2
fake shasum <<'SH2'
#!/bin/bash
cat > /dev/null; [ ! -e "$S/bad-sum" ]
SH2
fake unzip <<'SH2'
#!/bin/bash
zip=$2 to=$4
case "$zip" in
  *platform-tools*) mkdir -p "$to/platform-tools"; cp "$S/adb" "$to/platform-tools/adb" ;;
  *emulator-*) mkdir -p "$to/emulator"; cp "$S/emulator" "$to/emulator/emulator" ;;
  *) d=${zip##*/}; mkdir -p "$to/${d%%-37*}" ;;
esac
SH2
fake sysctl <<'SH2'
#!/bin/bash
[ -e "$S/intel" ] && exit 1; echo 1
SH2
fake nc <<'SH2'
#!/bin/bash
[ -e "$S/port-taken" ]
SH2
fake pgrep <<'SH2'
#!/bin/bash
[ -e "$S/running" ]
SH2
fake ioreg <<'SH2'
#!/bin/bash
cat "$S/usb" 2>/dev/null
SH2
printf '#!/bin/bash\n:\n' | tee "$WORK/bin/pkill" "$WORK/bin/sips" > /dev/null
printf '#!/bin/bash\nexec /bin/sleep 0.05\n' > "$WORK/bin/sleep"
chmod +x "$WORK/bin/"*

cat > "$S/emulator" <<'SH2'
#!/bin/bash
echo "$*" >> "$S/emulator.log"
if [ -e "$S/crash-once" ]; then rm "$S/crash-once"; exit 1; fi
name=$2; echo "$name" > "$S/running"
trap 'rm -f "$S/running"; exit' TERM
until [ -e "$S/quit" ] || [ ! -e "$S/running" ]; do /bin/sleep 0.05; done
SH2
cat > "$S/adb" <<'SH2'
#!/bin/bash
[ "$1" = devices ] && { cat "$S/devices" 2>/dev/null; exit; }
shift 2
echo "$*" >> "$S/adb.log"
case "$*" in
  "emu avd name") [ -e "$S/running" ] && printf '%s\r\nOK\r\n' "$(cat "$S/running")" ;;
  "emu kill") rm -f "$S/running" ;;
  "shell getprop sys.boot_completed") [ -e "$S/running" ] && echo 1 ;;
  *mWakefulness*) echo "mWakefulness=$(cat "$S/wake" 2>/dev/null || echo Awake)"; echo "isKeyguardShowing=$([ -e "$S/locked" ] && echo true || echo false)" ;;
  *"locksettings get-disabled") [ -e "$S/locked" ] && echo false || echo true ;;
  *KEYCODE_WAKEUP) echo Awake > "$S/wake" ;;
  push*) cat "$2" > "$S/pushed" && echo "${2##*/} $3" > "$S/pushed-as" || exit 1 ;;
  install*) [ ! -e "$S/no-install" ] || { echo "Failure"; exit 1; }; cp "${!#}" "$S/installed.apk" ;;
  *"am start"*) [ -e "$S/no-start" ] && echo "Error: no such activity" || printf 'Status: ok\nLaunchState: COLD\nTotalTime: 321\n' ;;
  *"uiautomator dump"*) cat "$S/screen.xml" ;;
  *"wm size; wm density"*) printf 'Physical size: 1080x2400\r\nPhysical density: 420\r\n'; [ -e "$S/keyboard" ] && echo mInputShown=true ;;
  "shell wm density") printf 'Physical density: 420\r\nOverride density: 320\r\n' ;;
  *screencap*) echo "a picture" ;;
esac
exit 0
SH2
chmod +x "$S/adb" "$S/emulator"
cp "$S/adb" "$HOME/Library/Android/sdk/platform-tools/adb"
cat > "$S/screen.xml" <<'XML'
<?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
<node class="android.widget.FrameLayout" package="com.example.app" bounds="[0,0][1080,2400]" text="" content-desc="" resource-id="" clickable="false" enabled="true">
<node class="android.widget.Button" package="com.example.app" bounds="[100,200][300,300]" text="Save" content-desc="" resource-id="com.example.app:id/save" clickable="true" enabled="true"/>
<node class="android.widget.Button" package="com.example.app" bounds="[100,400][300,500]" text="Item" content-desc="" resource-id="" clickable="true" enabled="true"/>
<node class="android.widget.Button" package="com.example.app" bounds="[100,600][300,700]" text="Item" content-desc="" resource-id="" clickable="true" enabled="true"/>
<node class="android.widget.Button" package="com.example.app" bounds="[100,800][300,900]" text="Send" content-desc="" resource-id="" clickable="true" enabled="false"/>
<node class="android.widget.TextView" package="com.example.app" bounds="[100,1000][300,1100]" text="A title" content-desc="" resource-id="" clickable="false" enabled="true"/>
</node></hierarchy>
XML
export PATH="$WORK/bin:$PATH"

# Two projects, each a holder of its own. The first has a build.
for p in one two; do mkdir -p "$WORK/$p"; git -C "$WORK/$p" init -q; done
cat > "$WORK/one/.device-tools" <<'CFG'
# How to build and start the app.
android_app=com.example.app
android_activity=com.example.app.MainActivity
android_build=sh build.sh debug
android_apk=out/app.apk
CFG
echo 'echo "built $*" >> "$S/build.log"; mkdir -p out; echo "apk $*" > out/app.apk' > "$WORK/one/build.sh"

one() { (cd "$WORK/one" && bash "$ROOT/bin/emu" "$@" < /dev/null); }
two() { (cd "$WORK/two" && bash "$ROOT/bin/emu" "$@" < /dev/null); }

passed=0 failed=0
ok() { # ok NAME COMMAND...
  local name=$1; shift
  if "$@"; then passed=$((passed + 1)); else failed=$((failed + 1)); echo "FAIL  $name"; fi
}
check() { # check NAME WANT_EXIT EXPECT COMMAND...
  local name=$1 want=$2 expect=$3 out status=0
  shift 3
  out=$("$@" 2>&1) || status=$?
  if [ "$status" -eq "$want" ] && grep -Eq -- "$expect" <<< "$out"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1)); echo "FAIL  $name (exit $status, wanted $want)"; sed 's/^/      /' <<< "$out"
  fi
}
did() { grep -Fxq -- "$1" "$S/adb.log"; }
never() { ! grep -Eq -- "$1" "$S/adb.log" 2>/dev/null; }
B="$HOME/device-tools-emulator"

# --- Install and start -----------------------------------------------------------------------
check "no command prints the commands" 2 "emu boot" one
check "an unknown command does too" 2 "emu boot" one frobnicate
check "before setup, boot says what to do" 1 "Run: emu setup" one boot
touch "$S/bad-sum"
check "a wrong checksum stops the install" 1 "checksum mismatch" one setup
rm "$S/bad-sum"
check "setup" 0 "^Ready: $B " one setup
ok "  takes the Apple silicon emulator" grep -q 'emulator-darwin_aarch64' "$S/curl.log"
ok "  and image" grep -q '^arm64-v8a-37' "$S/curl.log"
ok "  and says so in the device's settings" grep -q '^abi.type = arm64-v8a$' "$B/avd/device-tools.avd/config.ini"
check "setup again downloads nothing" 0 "Have platform-tools" one setup
touch "$S/intel"
check "an Intel Mac" 0 "^Ready" env EMU_NAME=intel bash "$ROOT/bin/emu" setup
ok "  takes the Intel emulator" grep -q 'emulator-darwin_x64' "$S/curl.log"
ok "  and image" grep -q '^image.sysdir.1 = system-images/android-37.0/default/x86_64/$' "$HOME/intel-emulator/avd/intel.avd/config.ini"
rm "$S/intel"
check "a call before boot says what to do" 1 "Run: emu boot" one ui
touch "$S/port-taken"
check "another program's port" 1 "port 5640 belongs to something else" one boot
rm "$S/port-taken"; touch "$S/crash-once"
check "boot, after one crash" 0 "^Booted device-tools on emulator-5640" one boot
ok "  tried twice" [ "$(wc -l < "$S/emulator.log")" -eq 2 ]
check "boot again does nothing" 0 "^Already running" one boot
check "setup refuses while it runs" 1 "Run: emu stop" one setup
check "who" 0 "^free" one who
echo other > "$S/running"
check "another emulator on the port is not touched" 1 "is not running" one adb shell ls
echo device-tools > "$S/running"

# --- A build ------------------------------------------------------------------------------------
check "build" 0 "TotalTime: 321" one build --fast "two words"
ok "  runs the project's command, with the arguments" grep -Fxq 'built debug --fast two words' "$S/build.log"
ok "  installs what it built" grep -Fxq 'apk debug --fast two words' "$S/installed.apk"
ok "  starts the app's activity" did "shell am start -W -n com.example.app/com.example.app.MainActivity"
ok "  leaves no upload behind" [ -z "$(find "$B" -name "upload-*")" ]
check "  and holds the emulator" 0 "^held by .*/one \(installed a build\), 10 min left" one who
check "another project is refused" 3 "another worktree holds the emulator: .*/one" two ui
check "  its install too, before the upload" 3 "holds the emulator" two install "$WORK/one/out/app.apk"
check "  its release too" 3 "holds the emulator" two release
check "release" 0 "^Released" one release
check "  then the other gets in" 0 "Save" two ui
rm -f "$S/build.log"
two claim 5 "a look" > /dev/null
check "a held emulator stops a build before it compiles" 3 "holds the emulator" one build
ok "  so nothing was built" [ ! -e "$S/build.log" ]
two release > /dev/null
touch "$S/no-install"
check "a failed install" 1 "Failure" one install "$WORK/one/out/app.apk"
check "  gives the emulator back" 0 "^free" one who
rm "$S/no-install"
check "no such file" 2 "no such file" one install nothing.apk
touch "$S/no-start"
check "an app that does not start fails" 1 "did not start" one launch
rm "$S/no-start"
check "launch by name" 0 "LaunchState" two launch com.other/.Main
ok "  starts that one" did "shell am start -W -n com.other/.Main"
check "a project with no .device-tools" 2 "says how to build" two build
echo 'android_apps=x' > "$WORK/two/.device-tools"
check "a misspelled key" 2 "unknown key .*android_apps" two build
echo 'android_app=x' > "$WORK/two/.device-tools"
check "a missing key" 2 "needs android_app and android_activity" two launch
one release > /dev/null

# --- Two calls at once -------------------------------------------------------------------------------
/usr/bin/lockf -s "$B/lock" /bin/sleep 1.5 & holder=$!
/bin/sleep 0.2
check "a call that finds the lock held waits, then says so" 1 "busy with another call" env EMU_LOCK_WAIT=0 bash "$ROOT/bin/emu" ui
check "  or gets in when it is let go" 0 "Save" two ui
wait "$holder"
expires() { head -1 "$B/lease"; }
now=$(date +%s)
printf '%s\n%s:%s\nold\n' $((now + 60)) "$(hostname -s)" "$(cd "$WORK/one" && pwd -P)" > "$B/lease"
one ui > /dev/null
ok "each call renews its holder's lease" [ "$(expires)" -ge $((now + 590)) ]
printf '%s\nother-mac:/a/tree\nan older copy of this tool\n' $((now + 600)) > "$B/lease"
check "a lease in the three-line format is respected" 3 "other-mac:/a/tree \(an older copy" one ui
rm "$B/lease"
one claim 5 here > /dev/null
check "EMU_HOLDER=. is the caller's folder, not everyone's" 3 "holds the emulator" env -C "$WORK/two" EMU_HOLDER=. bash "$ROOT/bin/emu" release
check "EMU_HOLDER that is no folder" 2 "not a folder" env EMU_HOLDER=/no/such bash "$ROOT/bin/emu" who
one release > /dev/null

# --- Claims ----------------------------------------------------------------------------------------
check "claim" 0 "^Claimed: .*/one \(dark mode\), 30 min left" one claim 30 "dark mode"
check "a shorter claim does not shorten it" 0 "30 min left" one claim 5 again
check "no reason" 2 "usage: emu claim" one claim 5
check "--help" 2 "usage: emu claim \[--wait\]" one claim --help
check "a wait checks its words before it waits" 2 "usage: emu claim" one claim --wait 5
check "too long" 2 "usage: emu claim" one claim 999 why
printf '1\nx\nold\n' > "$B/lease"
check "a lease ends by itself" 0 "^free" two who

# --- The line ----------------------------------------------------------------------------------------
Q="$B/queue"
until_true() { for _ in $(seq 100); do "$@" && return; /bin/sleep 0.1; done; return 1; }
waiting() { [ "$(find "$Q" -type f -name '[0-9]*' | wc -l)" -eq "$1" ]; }
mkdir -p "$WORK/three"
three() { (cd "$WORK/three" && bash "$ROOT/bin/emu" "$@" < /dev/null); }
check "a wait for a free emulator claims it at once" 0 "^Claimed: .*/one \(now\), 5 min left" one claim --wait 5 now
ok "  and leaves the line" waiting 0
check "a refusal says how to wait" 3 'emu claim --wait <minutes>' two ui
check "a wait gives up at its limit" 3 "number 1 in line. Held by .*/one" env -C "$WORK/two" EMU_WAIT_SECONDS=0 bash "$ROOT/bin/emu" claim --wait 5 short
ok "  and leaves the line" waiting 0
two claim --wait 5 second > "$S/two.out" 2>&1 & w2=$!
until_true waiting 1; /bin/sleep 1.1  # Arrivals count in seconds.
three claim --wait 5 third > "$S/three.out" 2>&1 & w3=$!
until_true waiting 2; until_true grep -q "number 2 in line" "$S/three.out"
ok "two wait, and the later one is second" grep -q "number 2 in line" "$S/three.out"
one release > /dev/null
wait "$w2"; ok "the first to come gets it" grep -q '^Claimed: .*/two (second)' "$S/two.out"
ok "  while the next one still waits" kill -0 "$w3"
check "the last holder cannot take it back first" 3 "holds the emulator: .*/two" one claim 5 again
two release > /dev/null
wait "$w3"; ok "then the next one" grep -q '^Claimed: .*/three (third)' "$S/three.out"
three release > /dev/null
ok "  and the line is empty" waiting 0
printf '%s\nits turn\n' "other-mac:/a/tree" > "$Q/1000-other"
check "a free emulator is kept for the next in line" 3 "next in line for the emulator: other-mac:/a/tree \(its turn\)" one ui
check "  a release is not refused" 0 "^Released" one release
touch -t 202001010000 "$Q/1000-other"
check "  a waiter that stopped calling is passed over" 0 "Save" one ui
rm "$Q/1000-other"
one claim 5 here > /dev/null
# exec, so that $! is the waiter itself and the signal goes nowhere else.
(cd "$WORK/two" && exec bash "$ROOT/bin/emu" claim --wait 5 stopped) < /dev/null > /dev/null 2>&1 & stopped=$!
until_true waiting 1
kill "$stopped"; wait "$stopped" 2> /dev/null
ok "a wait that is stopped leaves the line" until_true waiting 0
check "a wait by the holder extends its claim" 0 "15 min left" one claim --wait 15 more
one release > /dev/null
/usr/bin/lockf -s "$B/lock" /bin/sleep 7 & holder=$!
/bin/sleep 0.2
two claim --wait 5 busy > "$S/busy.out" 2>&1 & w2=$!
until_true grep -q "busy with another call" "$S/busy.out"
ok "a wait goes on while another call has the lock" kill -0 "$w2"
wait "$holder"; wait "$w2"; ok "  and gets its turn after" grep -q '^Claimed: .*/two (busy)' "$S/busy.out"
two release > /dev/null

# --- The screen --------------------------------------------------------------------------------------
check "ui in dp" 0 '^38,76 76x38 +Button "Save" #save tap' one ui
check "tap by label" 0 '^Tapped .*"Save"' one tap save
ok "  in the middle of it" did "shell input tap 200 250"
check "tap by id" 0 '#save' one tap --id save
check "two matches are listed" 1 "index 1: .*Item" one tap item
check "  and picked" 0 "Tapped" one tap item --index 1
ok "  the second" did "shell input tap 200 650"
check "a disabled button" 1 "is disabled" one tap send
check "plain text" 1 "is plain text" one tap "a title"
check "not there" 1 "is not on screen. Scroll, or run: emu ui" one tap nothing
check "  and says what is" 1 '^  38,76 76x38 +Button "Save" #save tap' one tap nothing
check "  and where" 1 "^com.example.app.*, to tap:" one tap nothing
check "tap at a point in dp" 0 "^Tapped 10,20" one tap --at 10,20
ok "  scaled by the density in force" did "shell input tap 20 40"
check "a bad point" 2 "usage: emu tap --at" one tap --at "1;reboot"
one type "a b & c" > /dev/null
ok "type escapes for the device's shell" did 'shell input text a%sb%s\&%sc'
one type "~" > /dev/null; ok "  a tilde too" did 'shell input text \~'
one type "=5" > /dev/null; ok "  and an equals sign" did 'shell input text =5'
echo "a file" > "$WORK/one/f.txt"; one adb push f.txt /sdcard/ > /dev/null
ok "adb finds a file in the caller's folder" grep -q "a file" "$S/pushed"
check "push" 0 "" one push f.txt /sdcard/Download/
ok "  the file" grep -q "a file" "$S/pushed"
ok "  under its own name" grep -Fxq "f.txt /sdcard/Download/" "$S/pushed-as"
ok "  leaves nothing behind" [ -z "$(find "$B" -name "upload-*")" ]
mkdir "$B/upload-old"; touch -t 202001010000 "$B/upload-old"; one push f.txt /sdcard/ > /dev/null
ok "  nor what an earlier one left" [ ! -e "$B/upload-old" ]
check "push without a path" 2 "usage: emu push" one push f.txt
check "push of no file" 2 "no such file" one push nothing.txt /sdcard/
check "adb cannot be aimed at another device" 2 "emu picks the device" one adb -s PIXEL1 uninstall com.example.app
check "type refuses what the device cannot take" 2 "plain ASCII" one type "é"
one key back; ok "key" did "shell input keyevent KEYCODE_BACK"
one scroll down; ok "scroll" did "shell input swipe 540 1600 540 800 300"
png=$(one screenshot)
ok "screenshot" grep -q "a picture" "$png"
ok "  stays out of git" [ -z "$(git -C "$WORK/one" status --porcelain .sim-artifacts)" ]
check "the emulator's data can be cleared" 0 "" one adb shell pm clear com.example.app

# --- The phone -----------------------------------------------------------------------------------------
echo "android_protected=com.example.real com.example.app" > "$CONF"
check "no phone" 1 "need one phone.*plug it in" one --phone ui
printf '  | "bInterfaceClass" = 6\n  | "bInterfaceSubClass" = 1\n' > "$S/usb"
check "  one with debugging off" 1 "need one phone.*turn on USB debugging, in" one --phone ui
printf '  | "bInterfaceClass" = 255\n  | "bInterfaceSubClass" = 66\n' > "$S/usb"
check "  one that adb lost" 1 "need one phone.*unplug it" one --phone ui
echo "PIXEL1 unauthorized usb:1-1" > "$S/devices"
check "  one that does not trust this Mac" 1 "PIXEL1 unauthorized" one --phone ui
mkdir -p "$HOME/device-tools-phone"
printf '%s\n%s:%s\nold\n' $(($(date +%s) + 60)) "$(hostname -s)" "$(cd "$WORK/one" && pwd -P)" > "$HOME/device-tools-phone/lease"
one --phone ui > /dev/null 2>&1
ok "  and calls to it do not renew the lease" [ "$(head -1 "$HOME/device-tools-phone/lease")" -le $(($(date +%s) + 60)) ]
rm "$HOME/device-tools-phone/lease"
echo "PIXEL1 device usb:1-1 model:Pixel" > "$S/devices"
check "the phone" 0 "Save" one --phone ui
check "  has no boot" 2 "emu boot" one --phone boot
two claim 5 "the emulator" > /dev/null
check "  and a lease of its own" 0 "^Claimed: .*/one" one --phone claim 5 "the phone"
two release > /dev/null
: > "$S/adb.log"
for c in "uninstall com.example.app" "shell pm clear com.example.app" "shell pm clear --user 0 com.example.real" \
  "shell for p in com.example.real; do pm clear \$p; done" "shell echo com.example.real | xargs pm clear" \
  "shell run-as com.example.real rm -rf files" "shell pm uninstall -k com.example.real" "shell pm clear com.example.real; ls" "shell pm clear 'com.example.real'"; do
  check "protected: $c" 2 "deletes the data of com.example" one --phone adb "$c"
done
check "  as separate words" 2 "deletes the data" one --phone adb shell pm clear com.example.real
check "  with one more from the project" 2 "deletes the data of com.more" env EMU_PROTECTED=com.more bash "$ROOT/bin/emu" --phone adb uninstall com.more
check "  which does not replace the Mac's list" 2 "deletes the data" env EMU_PROTECTED=com.more bash "$ROOT/bin/emu" --phone adb uninstall com.example.real
ok "  and none reached the phone" never "uninstall|clear|rm -rf"
check "looking at it is fine" 0 "" one --phone adb shell run-as com.example.real ls files
for v in "com.a.real,com.b.real" "com.a.*" "'com.a.real'"; do
  check "a list that would protect nothing: $v" 2 "takes app ids with spaces" env EMU_PROTECTED="$v" bash "$ROOT/bin/emu" --phone who
done
check "a test build beside it may go" 0 "" one --phone adb uninstall com.example.app.perf
echo Asleep > "$S/wake"
check "an asleep phone with no screen lock wakes" 0 "Save" one --phone ui
echo Asleep > "$S/wake"; touch "$S/locked"
check "a locked one stops the call" 1 "locked or asleep" one --phone tap save
rm "$S/locked" "$S/wake"
echo "PIXEL2 device usb:1-2 model:Pixel" >> "$S/devices"
check "two phones" 1 "need one phone" one --phone ui

rm "$S/devices"; mv "$HOME/Library/Android/sdk/platform-tools" "$WORK/pt"
echo "PIXEL1 device usb:1-1 model:Pixel" > "$S/devices"
[ -x /opt/homebrew/share/android-commandlinetools/platform-tools/adb ] ||
  check "a phone with only emu's own adb" 0 "Save" one --phone ui
mv "$WORK/pt" "$HOME/Library/Android/sdk/platform-tools"

# --- Another Mac ----------------------------------------------------------------------------------------
printf 'ios_device=x\nandroid_host=home-mac away-mac\nandroid_name=shared\n' > "$CONF"
check "no host answers" 1 "cannot reach .* home-mac away-mac" one who
echo away-mac > "$S/host-up"; mkdir -p "$S/far/shared-emulator"
check "the second host" 0 "not running" one who
check "  has the lease, in its own home" 0 "^Claimed" one claim 5 far
ok "  under the config's name" [ -f "$S/far/shared-emulator/lease" ]
cp -R "$B/sdk" "$S/far/shared-emulator/"; echo shared > "$S/running"
check "a build made here goes there" 0 "TotalTime" one build
ok "  whole" grep -Fxq "apk debug" "$S/installed.apk"
echo "far file" > "$WORK/one/it's far.txt"
check "  so does a pushed file" 0 "" one push "it's far.txt" /sdcard/
ok "    whole, under its own name" grep -Fxq "it's far.txt /sdcard/" "$S/pushed-as"
ok "    from there" grep -Fxq "far file" "$S/pushed"
one type "=5 ~x don't" > /dev/null
ok "  and text the shell there would change" did "shell input text =5%s~x%sdon\\'t"
check "  in a claim's reason too" 0 "\\(=dark ~ \\\$HOME\\)" one claim 6 '=dark ~ $HOME'
two claim --wait 5 "over SSH" > "$S/far.out" 2>&1 & far=$!
until_true grep -q "number 1 in line" "$S/far.out"
rm "$S/host-up"; /bin/sleep 0.5
ok "a wait lives through a network that drops" kill -0 "$far"
echo away-mac > "$S/host-up"; one release > /dev/null
wait "$far"; ok "  and gets its turn after" grep -q '^Claimed: .*/two (over SSH)' "$S/far.out"
two release > /dev/null
echo device-tools > "$S/running"
check "EMU_HOST=local is this Mac" 0 "running" env EMU_HOST=local EMU_NAME=device-tools bash "$ROOT/bin/emu" who
echo 'android_hots=x' > "$CONF"
check "a misspelled key in the config" 2 "unknown key .*android_hots" one who
echo 'android_host' > "$CONF"
check "a line that is no setting" 2 "not key=value" one who
echo 'android_name=a/../b' > "$CONF"
check "a name with a path in it" 2 "not a plain name" one who
rm "$CONF"; ln -s "$WORK/gone" "$CONF"
check "a dangling config link" 2 "cannot read" one who
rm "$CONF"

# --- Stop ------------------------------------------------------------------------------------------------
check "stop" 0 "^Stopped" one stop
ok "  saves the disk first" did "shell sync"
check "stop again" 0 "^Not running" one stop
one boot > /dev/null
touch -t 202001010000 "$B/used"; for _ in $(seq 40); do [ -e "$S/running" ] || break; /bin/sleep 0.05; done
ok "an emulator nobody used stops itself" [ ! -e "$S/running" ]
one boot > /dev/null; two claim 5 "still looking" > /dev/null
touch -t 202001010000 "$B/used"; /bin/sleep 0.5
ok "  unless someone holds it" [ -e "$S/running" ]

echo "emu-check: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
