# device-tools

One iOS Simulator and one Android emulator, shared by every project and every AI agent
session. `bin/sim` drives the first and `bin/emu` the second. Each works without the other:
for Android only, skip to [Android](#android).

When several coding agents (Claude Code, Codex and others) check their work on the iOS
Simulator, they boot extra devices, tap on each other's screens and leave devices running
that hold about 4.5 GB each. `bin/sim` puts every call through one wrapper. It:

- takes a **lock**, so only one call touches the device at a time,
- keeps a **lease**, so one holder (a checkout or worktree) has the device across calls,
- keeps a **line**, first come first served, for holders that wait,
- replaces a stale `idb_companion` after an Xcode update,
- stops a call that hangs, and logs every call to a usage log (`sim stats` sums it up),
- shuts an idle device down and deletes its wallpaper snapshot cache (`sim idle-shutdown`).

`ios/scripts/` has the tools that drive the device through its accessibility tree: find and
tap by label, scroll, type, launch apps, crop screenshots and compare layouts. `skills/ios/` is
a [Claude Code](https://docs.claude.com/en/docs/claude-code) skill that teaches an agent
to use it, on the same Mac or over SSH on another one.

The scripts do not need `sim`:
`python3 ios/scripts/navigator.py --help` runs on its own, without the lock. `sim run` fronts
any script the same way, so you can wrap another tool (XcodeBuildMCP, Maestro, Appium) in
a project script of your own and run it under the lock with `sim run`. See "Scripts".

## Requirements

- macOS with Xcode (for `xcrun simctl`).
- [idb](https://github.com/facebook/idb), Meta's iOS Development Bridge:
  `brew install facebook/fb/idb-companion` and `pipx install fb-idb`.
- Python 3.9 or later, so the `python3` that comes with macOS works. The scripts use
  only the standard library, except `visual_diff.py`, which needs Pillow. The Python that
  idb itself runs under should be 3.11 or later: with an older one, each tap and read
  runs the slower `idb` command.
- Optional: GNU coreutils (`brew install coreutils`) for the `timeout` that stops a hung
  call. Without it, calls run with no time limit.

## Install

```sh
git clone https://github.com/m-brady/device-tools.git ~/Code/device-tools
mkdir -p ~/bin && ln -s ~/Code/device-tools/bin/sim ~/bin/sim
xcrun simctl list runtimes | grep iOS || xcodebuild -downloadPlatform iOS   # several GB
xcrun simctl create device-tools "iPhone 16 Pro"
~/bin/sim boot && ~/bin/sim run sim_health_check.sh
```

A new Xcode comes without an iOS runtime, and `simctl create` fails without one. To type
`sim` alone, as the examples here do, put `~/bin` on your `PATH`:
`echo 'export PATH="$HOME/bin:$PATH"' >> ~/.zprofile`, then open a new terminal.

`sim` uses `SIM_DEVICE`, else `ios_device` from the config, else the device named
`device-tools`, else the one booted device.

For Claude Code, link the skill:

```sh
mkdir -p ~/.claude/skills && ln -s ~/Code/device-tools/skills/ios ~/.claude/skills/ios-simulator-shared
```

If the simulator runs on another Mac, install `sim` there, and set `SIM_HOST` on this
one to its SSH host name (or several names, tried in order). The skill's
`scripts/sim-remote.sh` then runs each call over SSH and copies screenshots back.

To shut the device down when it has been idle for 30 minutes, copy
`examples/sim-idle.plist` to `~/Library/LaunchAgents/`, and load it with
`launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/sim-idle.plist`.

## Config

Optional: `~/.config/device-tools/config` holds what is true for this Mac. Lines are
`key=value` with no spaces around `=`; a line that starts with `#` is a comment. It is read
line by line and never run. An environment variable wins over it.

| Key | Default | What |
| --- | --- | --- |
| `ios_device` | `device-tools` | The device's name or UDID. |
| `ios_disabled_services` | `off` | `on` turns off the iOS services in `ios/disabled-services` at each cold boot, or name a list of your own. See "Disabled services". |
| `ios_state_dir` | `~/.local/state/device-tools` | Where the lock, lease and line are. |
| `ios_state_name` | `ios-sim` | What their names start with. |
| `ios_usage_log` | `~/Library/Logs/device-tools/sim-usage.tsv` | The usage log. |
| `ios_tests_reason` | `app tests` | A claim with this reason is never handed to the next in line. See "The line". |

Set `ios_state_dir` and `ios_state_name` only when other tools on the Mac already use
those files, and never while a call is running: two callers with different names do not
refuse each other. For the same reason, a config that cannot be read, or an unknown
key, stops every call with exit 2. So does a state folder that does not exist.

## Commands

| Command | What |
| --- | --- |
| `sim boot [--restart [--all-services]]` | Boot the device. `--restart` shuts it down first and connects a new companion, for taps that all fail. `--all-services` turns every iOS service on until the next cold boot. |
| `sim run <script> [args]` | Run a script from `ios/scripts/` (a bare name: no `/`, no `..`). `{art}` in an argument is this run's artifact folder. |
| `sim screenshot [full\|half\|quarter\|thumb]` | Capture the screen (default `half`) and print the PNG path. |
| `sim openurl <url>` | Open an `http://`, `https://` or `<scheme>://` URL on the device. Takes the 10-minute lease, as `install` does. |
| `sim install <app-path>` | Install a `.app` and take the 10-minute lease. |
| `sim ui appearance [light\|dark]` | Read or set light or dark mode. A change takes the 10-minute lease, as `openurl` does. |
| `sim ui content_size [<size>\|increment\|decrement]` | Read or set the text size. A change takes the lease too. |
| `sim ui button lock [--duration <s>]` | Press the lock button. `--duration 0.05` wakes the device. |
| `sim claim <minutes> "<reason>"` | Hold the device for 1 to 180 minutes. A second claim only extends. |
| `sim claim --wait <minutes> "<reason>"` | The same, but wait in line when another holder has the device. Exits 0 holding it. Gives up after 2 hours with exit 3. |
| `sim claim --keep <minutes> "<reason>"` | The same, for a check that must keep its state: this lease is not handed to the next in line. Goes with `--wait` too. |
| `sim release` | End this holder's lease. |
| `sim restore <own reason> <kind> <expires> <session> <reason>` | Undo a claim made over this holder's own lease, with the fields `who --raw` printed before it. For a script that claims for its own run. A lease with another reason is kept; a claim that has run out meanwhile ends. |
| `sim release-session <id> [--auto-only]` | End the lease only if this holder holds it and Claude Code session `<id>` took it. `--auto-only` keeps a claim and exits 4. For hooks. |
| `sim who [--raw]` | `free`, or who holds the device, why and until when, then who waits in line. `--raw` prints `free`, `other`, or this holder's lease as `<kind> <expires> <session> <reason>`. |
| `sim stats [days]` | Sum up the usage log (default 30 days): calls, failures, average, longest, p50 and p95 time per command, then outcomes, failure reasons, who refused whom, leases that ran out, the waits in line, and what the holds were spent on. |
| `sim idle-shutdown [minutes] [--dry-run]` | Shut the device down when no call holds the lock, no lease is live, no `xcodebuild` runs, and nothing booted or used it for that many minutes (default 30). Then delete the wallpaper snapshot cache of a device that is down. |
| `sim shell <command...>` | Run a command in the holder folder with the login PATH. It takes no lock: not for device commands. |

Exit codes: 0 ok, 1 failed (including a busy lock), 2 usage, 3 another holder has the
lease or is next in line, or a wait reached its limit, 4 `release-session --auto-only`
kept a claim, 124 or 137 the time limit.

## The lease

The holder is a directory: `$SIM_HOLDER`, else the git top level of the working
directory, else the working directory, always as a physical path. While a holder has a
lease, every other holder's `boot`, `run`, `screenshot`, `openurl`, `install`, `ui`,
`claim` and `release` exit 3 and name it. A lease ends at its expiry, at `release`, or when its
holder directory is removed. Each call from the holder renews it to at least 10 minutes,
unless it is about to go to the next in line. `openurl`, `install` and a `ui` change take a
10-minute lease when none is held, and give it back if they fail; a lease already held
stays. A `ui` setting outlives the lease: put it back before you release.

The holder is the folder, not the agent session. One session that holds the lease from one
checkout is refused in another, because its parallel workers in separate worktrees must be
kept apart. The message then says that this session holds it, and from which folder.

When a lease ends, Safari stops on the device, because a page left open holds over 1 GB.
A lease that merely runs out keeps its page for its own holder, until that holder releases
or another holder calls.

## The line

Never retry a refused call in a loop. Run `sim claim --wait` as a background command: it
exits when the device is yours.

```
$ sim claim --wait 20 "check the login screen"
Queued: 2nd in line. Held by other-checkout, at most 30 min left.
Your turn.
Claimed: /path/to/holder (check the login screen), until 11:29:08, 20 min left
```

- First come, first served. The minutes count from the claim, not from joining.
- While no lease is live and another holder is first in line, `boot`, `run`,
  `screenshot`, `openurl`, `install` and `claim` exit 3 and name it.
- A holder that has the lease already extends it at once.
- **A long lease goes to the next in line.** When the holder has had the device for 15
  minutes and another holder waits, the lease gets 3 more minutes. The holder's calls do
  not extend it past that, and then the device changes hands, never in the middle of a
  call. Two leases are left alone: one taken with `claim --keep`, and one whose reason is
  `ios_tests_reason`.
- While others wait, a holder's call prints `2 waiting, longest 14 min. Release when
  done.` on stderr, and when the device goes to the next in line: at most once a minute,
  and on every call in the last 3 minutes.
- A waiter takes the lock only at its turn, or for a moment to set those 3 minutes. It leaves the line without a claim when
  nothing reads its output any more, on a signal, when its holder folder is removed, or
  when the lock stays busy for about 5 minutes at its turn (a stale lock, exit 1).

A call waits up to about 5 s for a busy lock, then exits 1. `release`, `restore` and
`release-session` do not wait, because the scripts and hooks that run them have their
own retries. A call that will be refused is refused before it takes the lock.

The lock outlives a restart. A call killed with `kill -9` leaves it behind, and every
later call then names its owner and its pid and exits 1. When that pid is gone, remove
`~/.local/state/device-tools/ios-sim.lock` by hand. `sim` never removes a lock
it did not take.

Artifacts land in `<holder>/.sim-artifacts/<run-id>/`. Add `.sim-artifacts/` to the
project's `.gitignore`.

## Environment

| Variable | Default | What |
| --- | --- | --- |
| `SIM_HOLDER` | git top level, else the working directory | The holder. Must be an existing directory. |
| `SIM_CONFIG` | `~/.config/device-tools/config` | Another config file. |
| `SIM_DEVICE` | `ios_device` in the config | Device name or UDID. A second booted device is refused, because the scripts drive the first booted one. |
| `SIM_TIMEOUT` | 60 | Seconds before `run`, `screenshot` or `openurl` is stopped. Needs coreutils `timeout`. |
| `SIM_BOOT_TIMEOUT` | 180 | Seconds `boot` waits for the device. |
| `SIM_PROJECT_SCRIPTS` | none | A project's own scripts folder. `run` looks there first, then in `ios/scripts/`, and `PYTHONPATH` gets `ios/scripts/`, so a project script can `import common`. |
| `SIM_STATE_DIR` | `ios_state_dir` in the config | Moves the lock, lease, queue, companion stamp and usage log, for tests. Used as it is: not made private, not checked. |
| `SIM_DEVICES_DIR` | `~/Library/Developer/CoreSimulator/Devices` | Where `idle-shutdown` prunes the poster cache. Read only with `SIM_STATE_DIR` set, so a stray variable cannot aim a delete. For tests. |
| `SIM_POSTER_WARN_KB` | 1048576 (1 GB) | `idle-shutdown` warns and exits 1 when the poster store is still larger after a prune. Read only with `SIM_STATE_DIR` set. For tests. |
| `SIM_HANDOVER_SECONDS`, `SIM_HANDOVER_WARNING` | 900, 180 | When a lease others wait for gets its last moment, and how long that leaves. Read only with `SIM_STATE_DIR` set. For tests. |
| `SIM_IDB_CLIENT` | none | How the scripts read the screen and tap. Unset: one connection to `idb_companion` for a whole script, with the `idb` command as the fallback. `cli`: only the command. `debug`: as unset, and say on stderr why a call used the command. |
| `SIM_PATH_PREFIX` | `~/.local/bin:~/.pyenv/shims:/opt/homebrew/bin` | Put before PATH for every device command, so idb is found from a non-login shell. |
| `CLAUDE_CODE_SESSION_ID` | set by Claude Code | Recorded in the lease and the log. |

## Scripts

`sim run <script>` runs a Python (`.py`) or Bash (`.sh`) script from the project's
folder (`SIM_PROJECT_SCRIPTS`), else from `ios/scripts/`, under the lock and the time limit,
with the holder folder as its working directory. Every script gets the same treatment:

- `SIM_ARTIFACT_DIR` is this run's folder, and `{art}` in an argument becomes its path.
  What a script leaves there is listed after the run.
- `SIM_UDID` is the resolved device, when it resolves. `common/device_utils.py` uses it
  when no `--udid` is passed.
- `PYTHONPATH` has `ios/scripts/`, so a project script can `import common`.
- `navigator.py` says why it failed in `$SIM_ARTIFACT_DIR/.reason`, a short code such as
  `not-found`, which is logged as the reason and never listed as an artifact.
- The log keeps only option names (see field 10 below).

`sim shell <command...>` runs any command with the login PATH, but takes no lock.

## State files

Every copy of `sim` that one user runs must agree on these, or they stop refusing each
other. The lock, lease, queue and companion stamp live in
`~/.local/state/device-tools/`, a folder only that user can open (0700). Simulators
are per user, so are these: two accounts on one Mac each have their own device and their
own state. `sim` makes the folder on first use, tightens it back to 0700 if it was
opened up, and refuses to run if it is a link, a file, or someone else's. Over SSH, the
remote account's folder is the one that counts.

- the lock `ios-sim.lock` (a folder, holding an `owner` file),
- the lease `ios-sim.lease` (`tree=`, `expires=`, `kind=`, `reason=`, `session=` and
  `since=` lines; `kind` is `auto` or `claim`). `yield=` is when it must end because others
  wait, and `keep=1` marks a `claim --keep`,
- the companion stamp `.idb-companion-xcode-stamp`, the selected Xcode's modification
  time when the companion last started,
- the queue `ios-sim.queue` (a folder). Each waiter has one file named
  `<arrival, epoch milliseconds>-<pid>`, so the names sort in arrival order, with
  `tree=`, `session=`, `minutes=` and `reason=` lines. It is written by rename and again
  each second. A ticket 15 s old or more, or whose `tree` folder is gone, is skipped but
  not removed: its waiter may come back. Names that start with a dot are half-written,
- `sim-safari.pending`, a Safari stop that waits for its holder, and `sim-waiting.told`,
  when a holder was last told of the line,
- the usage log `~/Library/Logs/device-tools/sim-usage.tsv`, one line per call, with
  tab-separated fields:

  | # | Field | |
  | --- | --- | --- |
  | 1 | time | local, `%Y-%m-%dT%H:%M:%S%z` |
  | 2 | epoch seconds | |
  | 3 | holder | the holder folder's name |
  | 4 | session | the Claude Code session, `-` if none |
  | 5 | command | |
  | 6 | script | `run`'s script, `--wait` for a wait, else `-` |
  | 7 | exit status | |
  | 8 | milliseconds | a wait's is the time waited |
  | 9 | outcome | `ok`, `fail`, `timeout`, `lock-busy`, `lease-refused`, `kept`, `usage`, `expired` |
  | 10 | arguments | at most 300 characters: `run`'s option names, a claim's minutes and reason |
  | 11 | reason | `-` on success, the script's own code from `.reason` (`navigator.py` gives `not-found`, `off-screen`, `still-present` and others), else `exit-<status>`, or the outcome |
  | 12 | blocker | on `lease-refused`, the holder of the lease or the first in line; on `lock-busy`, the lock owner's holder, or `idle-shutdown` |
  | 13 | lease | `claim:<min>`, `extend:<min>`, `auto` (an `install` or `openurl` took one), or `held:<s>` when a lease ends, `held:?` when it has no start |
  | 14 | boot | `cold`, `warm` or `restart`, on `boot` |
  | 15 | memory free | percent, from `memory_pressure -Q`, on a cold boot or a restart |

  Empty fields are `-`. `idle-shutdown` and `stats` read fields by position, so **a new
  field goes at the end**.

  A lease that ran out, or whose holder folder is gone, gets a line of its own: command
  `lease-expired`, outcome `expired`, `expires=`, `kind=` and `reason=` in field 10, and
  how long it was held in field 13.

  The log omits URLs from `openurl`, the app path from `install`, and `shell`'s command.
  For `run`, it keeps option names and no values or positional arguments. An option right
  after another option is left out too, because it may be that one's value. Element IDs that
  `navigator.py` looks for get the first 12 hex digits of their SHA-256 hash, so repeated
  failures can be grouped; a predictable ID can be guessed from it. `gesture.py` and
  `screen_mapper.py` log all their arguments, which are numbers and modes.

## Idle shutdown

`sim idle-shutdown` takes the lock without waiting and keeps the device while any lease
is live, an `xcodebuild` runs, or the device booted or was used in the last 30 minutes. Then,
on a device that is down, it deletes the lock-screen wallpaper snapshot cache, which
grows by about 160 MB on every cold boot. It removes only folders that hold exactly
`PosterSnapshotCache.bundle` with a `cache.db`, warns and exits 1 on any other layout or
when the store is still over 1 GB, and never follows a link.

## Disabled services

With `ios_disabled_services=on`, `sim boot` turns off the iOS services listed in
`ios/disabled-services` (Siri, App Store, Mail, Health, the Lock Screen gallery and others)
each time it starts a device that is down. That saves about 1 GB of memory. Leave it off if
your app uses any of them. `sim boot --restart --all-services` turns them all on until the
next cold boot; after you set it back to `off`, run that once. When an iOS version ignores
the list, `boot` prints a NOTE and carries on.

## Check the result of an action

Choose a control that distinguishes the destination from the starting screen.
For example, to open and close a native sheet with a known close button ID:

```sh
sim run navigator.py --find-exact Settings --tap --expect-id settings-close
sim run navigator.py --find-id settings-close --tap --expect-gone-id settings-close --wait 3
```

An expectation requires a single `--tap` or `--tap-at`. The lock stays held across the
tap and the check, and only reads repeat. If verification fails, look at the screen
before repeating the action: the tap may already have taken effect.

The post-tap wait defaults to 5 seconds and accepts 0 to 5, as do `--wait-for` and
`--wait-gone`. Zero and `--assert-visible` request one read. A positive result requires
a nonempty frame centered in the viewport. Disabled elements count. An empty tree cannot
prove absence.

Safari page content is not in the accessibility tree. Use a screenshot, and tap in its
pixels: `half`, `quarter` and `thumb` scale each side to 50%, 25% and 12%. For a pixel at
(300, 600) in a 603 × 1311 image:

```sh
sim run navigator.py --tap-at 300,600 --screenshot-coords --screenshot-width 603 --screenshot-height 1311
```

## Android

`bin/emu` drives one Android 17 emulator, with no window, for every project on this Mac. It
installs its own pinned emulator and system image, and has its own name, port and adb server,
so an emulator you use from Android Studio is not touched.

### Set it up

You need macOS, `python3`, and about 8 GB of disk. `emu setup` downloads the emulator, its
system image and platform-tools from Google, under the
[Android SDK terms](https://developer.android.com/studio/terms): running it means you accept them. To build an app you also need what its own
project needs: a JDK and the Android SDK, from Android Studio or Homebrew.

```sh
git clone https://github.com/m-brady/device-tools.git ~/Code/device-tools
~/Code/device-tools/bin/emu setup     # downloads about 1.3 GB
~/Code/device-tools/bin/emu boot
mkdir -p ~/.claude/skills && ln -s ~/Code/device-tools/skills/android ~/.claude/skills/android-emulator-shared
```

Then, in your app's checkout, add the file below and run `~/Code/device-tools/bin/emu build`.

### A project's file

`.device-tools` at the project's root says how to build and start the app. Commit it.

```
android_app=com.example.app
android_activity=com.example.app.MainActivity
android_build=./gradlew --console=plain -q :app:assembleDebug
android_apk=app/build/outputs/apk/debug/app-debug.apk
```

`android_activity` is the full class name. `android_build` is a shell command, run at the
project's root with any arguments of `emu build` added. If the build says it cannot find Java,
set `JAVA_HOME` in your shell profile, for Android Studio's or for Homebrew's `openjdk@21`:

```sh
export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
export JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home
```

### Commands

`emu` with no arguments lists them. `setup`, `boot`, `build`, `ui`, `tap`, `type`, `scroll`,
`screenshot` and `release` do most of the work, and `emu adb <args>` does the rest.

- **The lease:** `build` and `install` hold the emulator for 10 minutes, and `claim` for up to
  180. The holder is the git checkout or worktree that the call comes from. Another one gets
  exit 3 and the holder's name.
- **The line:** `emu claim --wait <minutes> "<reason>"` waits while another holder has it, first
  come first served, and exits 0 once it is yours. Run it as a background command, never a loop
  of your own. While someone waits, a free emulator is kept for the first in line. It gives up
  after 2 hours with exit 3.
- **It stops itself** after 2 hours with no call and no lease. It uses about 3 GB of memory.
- **A phone:** `emu --phone <command>` drives the one phone on this Mac's USB, with a lock and
  a lease of its own.
- **Files:** `emu push <file> <path>` copies a file to the device, wherever the emulator runs, and
  `emu adb exec-out cat <file>` reads one back. `emu adb push` and `pull` use your own folder only
  while the emulator is on this Mac; on another one, their paths are there.

### Settings for one Mac

These go in the config file above, and every one is optional.

| Key | Meaning |
| --- | --- |
| `android_host` | SSH host of the Mac that runs the emulator, or several, tried in order. Without it, this Mac |
| `android_name` | The emulator's name, and the start of the folders with the locks and leases: `~/<name>-emulator` and `~/<name>-phone`. Default `device-tools`. Two callers with different names do not refuse each other |
| `android_protected` | App ids, separated by spaces, that `emu --phone adb` refuses to uninstall, clear or delete from. It stops mistakes; it is not a sandbox |

`EMU_HOST` (`local` for this Mac), `EMU_NAME`, `EMU_HOLDER` and `EMU_CONFIG` replace them for
one call, and `EMU_PROTECTED` adds to the list.

### Update or remove it

The versions and checksums are in `android/host.sh`. After a pull that changes them: `emu
stop`, `emu setup`, `emu boot`. To remove everything, `emu stop` and delete
`~/device-tools-emulator`.

## Tests

None of these needs a simulator: they use temporary state folders and fake `xcrun`,
`idb`, `ssh` and friends, so they are safe to run while the device is in use.

```sh
bash tests/sim-check.sh             # bin/sim, its parts side by side (about 30 s)
bash tests/sim-check.sh waiting     # one part of it
bash tests/sim-idle-check.sh        # sim idle-shutdown
bash tests/emu-check.sh             # bin/emu and android/
bash tests/sim-remote-check.sh      # skills/ios/scripts/sim-remote.sh
python3 -B tests/sim-navigation.py  # navigator.py, offline
python3 -B tests/sim-scripts.py     # the commands three scripts run
python3 -B tests/sim-idb-client.py  # the one idb connection and its fallback (Python 3.11 or later)
python3 -B tests/sim-benchmark.py   # counts idb calls on fixed trees
```

## Credits and license

MIT, see [LICENSE](LICENSE). The scripts in `ios/scripts/` began as
[conorluddy/ios-simulator-skill](https://github.com/conorluddy/ios-simulator-skill)
(MIT, © 2025 Conor Luddy) and have changed a lot since. Everything here drives
[idb](https://github.com/facebook/idb), which you install separately.
