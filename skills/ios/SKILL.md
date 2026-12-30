---
name: ios-simulator-shared
description: 'Drive or look at the iOS Simulator from any project: check a page or an app on iOS Safari or an iPhone, open a URL on the simulator, tap, type, scroll, take a simulator screenshot, and hold or release the device. The simulator is one device shared by every project and agent session, so every call goes through this skill''s wrapper.'
---

# The shared iOS Simulator

One iOS Simulator, shared by every project and every agent session. `~/bin/sim` on the
Mac that runs it guards it with a lock (one call at a time) and a lease (one holder
across calls). This skill's wrapper runs `sim` on this Mac, or over SSH on the Mac named
by `SIM_HOST`.

## Every call goes through the wrapper

`${CLAUDE_SKILL_DIR}` is the folder this `SKILL.md` is in. Claude Code sets it; with
another agent, use the folder's path in its place.

```bash
bash ${CLAUDE_SKILL_DIR}/scripts/sim-remote.sh who
bash ${CLAUDE_SKILL_DIR}/scripts/sim-remote.sh boot
bash ${CLAUDE_SKILL_DIR}/scripts/sim-remote.sh openurl https://example.com/page
# Safari page content requires screenshot coordinates. See the web workflow below.
bash ${CLAUDE_SKILL_DIR}/scripts/sim-remote.sh screenshot half      # prints a local PNG path; Read it
bash ${CLAUDE_SKILL_DIR}/scripts/sim-remote.sh release
```

- Write the full command each time, one call per Bash command. Claude Code refuses
  `S=...; bash $S run` in a worktree, because it cannot prove what a variable runs.
- Never raw `xcrun simctl` or `idb` for anything that changes the device, never the
  `booted` alias, and never boot a second device. Each booted device holds about 4.5 GB,
  and the scripts drive the first booted device.
- The exit status is `sim`'s: 0 ok, 1 failed or the lock is busy (retry in a moment), 2
  usage, 3 another holder has the lease or is next in line, 124 or 137 the time limit.
  255: the host could not be reached (`SIM_HOST`: one SSH host, or several to try in
  order).
- `SIM_TIMEOUT` (default 60 s for `run`, `screenshot`, `openurl`), `SIM_BOOT_TIMEOUT`
  (default 180 s) and `SIM_DEVICE` cross to the host when set, as does the session id.

## One holder at a time: the lease

Over SSH, the holder is a folder on the host named for this Mac and this checkout:
`~/.local/state/sim/holders/<this Mac>-<checkout folder>-<path hash>`. So each checkout or
worktree is its own holder, and its subagents share its lease. Without `SIM_HOST`, the
holder is the git top level of the working directory.

- `who` prints `free`, or the holder, its reason and its expiry, then who waits in line.
  Run it first.
- `openurl` and `install` take a 10-minute lease when none is held. Each later call from
  the same holder renews it to at least 10 minutes. A call that fails gives back a lease
  it took.
- `claim <minutes> "<reason>"` (1 to 180) before a check that waits: for the user, across
  a turn, or more than 10 minutes between calls. A second claim only extends.
- **`release` is the last step of every check.** Nothing releases the lease for you: a
  forgotten claim blocks every other session until it expires.
- While another holder has the lease, `boot`, `run`, `screenshot`, `openurl`, `install`,
  `ui`, `claim` and `release` exit 3 and name it. Never remove the lease file, and never
  go around the wrapper.
- If the refusal says *this Claude session already holds the simulator, from another
  folder*, run the call from there, or release it there. Don't retry.
- After 15 minutes, a lease that others wait for goes to the next in line, with 3 minutes'
  notice. `claim --keep` prevents that, for a check that must keep its state.
- **Wait with `claim --wait <minutes> "<reason>"`, never in a retry loop.** Run it as a
  background command (`run_in_background`) and do other work: it exits 0 when the device
  is yours, and you are resumed then. First come, first served, and the minutes count from
  the claim, so start at once. It gives up after 2 hours with exit 3. To leave the line,
  stop the background command.
- While others wait, each of the holder's calls prints `2 waiting, longest 14 min. Release
  when done.` on stderr. With the device free and another holder next in line, your calls
  exit 3 too: join the line.

## A web page, start to finish

1. `who`: it must print `free` with nobody in line, or name your holder. Otherwise
   `claim --wait`.
2. `boot`: boots the device, or does nothing when it is up.
3. `openurl <url>`: opens it in Safari and takes the lease.
4. Wait about 10 seconds for the page to load.
5. `screenshot half`, then Read the printed path.
6. `run navigator.py --tap-at X,Y` for a target in the page, and so on.
7. `release`.

**A page's own content is not in the tree** (checked on iOS 26).
`screen_mapper.py` and `--find-text` see only Safari's bar: Back, Page Menu, Tabs,
refresh, Address. For anything in the page, find the target in a screenshot and tap it
with `--tap-at`, in points. On an iPhone 16 Pro, `half` is 603 × 1311 pixels in portrait.
Use the actual PNG dimensions. For a target at
pixel (300, 600) on that image, use `run navigator.py --tap-at 300,600 --screenshot-coords
--screenshot-width 603 --screenshot-height 1311`.

To start Safari fresh: `run app_launcher.py --restart com.apple.mobilesafari`. `release`
stops Safari, so the next check starts it fresh.

Device settings: `ui appearance [light|dark]`, `ui content_size [<size>]` (`large` is the
default) and `ui button lock [--duration 0.05]` (lock, or a short press to wake). With no
value the first two print the current setting. Put a setting back before `release`.

## Verify the result

Use a selector that distinguishes the new screen from the old one. For a native
transition, append an expectation to a single tap in the same wrapper call.

- `run navigator.py --find-exact "Settings" --tap --expect-id settings-close`
- `run navigator.py --find-id settings-close --tap --expect-gone-id settings-close --wait 3`

The tap runs once. Only the reads repeat. A failed check can mean the action took
effect but verification failed. Inspect the current screen before deciding what to do.
For Safari page content and visual changes, inspect a fresh screenshot.

For a separate check use `run navigator.py --find-id settings-close --assert-visible`
or replace `--assert-visible` with `--wait-for 5` or `--wait-gone 3`. Waits hold the
shared lock and accept 0 to 5 seconds. The navigator shares five seconds across
device lookup, target search, tap and verification. Zero requests one read. Failed and
empty reads never prove absence. Disabled controls
count. A visible match means its center is in the viewport and cannot rule out occlusion.

## Navigation: tree first, screenshots second

1. `screen_mapper.py` lists the elements on screen: about 10 to 50 tokens.
2. `navigator.py --find-text X --tap` taps by label.
3. Start with `half` for visual checks. Use a full-resolution crop for fine detail.

- `--find-text` matches a substring and ignores case. Controls rank first, then whole-label
  matches. A text search that lands on plain text (`StaticText`, `Group`, `Other`) is
  refused, because the tap would do nothing; pass `--find-type StaticText` to tap it on
  purpose. `--find-exact` needs the whole label or value, with matching case.
- `--find-id` needs an accessibility identifier. `--find-type Button --index N` picks
  among equal labels (0-based, top to bottom); with `--find-text`, `--index` counts in
  ranked order.
- `navigator.py` refuses to tap an element whose center is off screen and says which way
  to scroll. `--force` taps anyway.
- `--tap-at X,Y` taps a point, in points (402×874 on an iPhone 16 Pro), not screenshot
  pixels, unless `--screenshot-coords` says so. Use it only
  when the tree has no element for the target.
- `gesture.py --scroll down` shows what is below (the finger swipes up), `--scroll up`
  what is above: three short swipes. `--swipe up|down|left|right` names the way the
  finger moves.
- A long press then a drag cannot be automated: idb's swipe has no dwell at the start, so
  it lands as a scroll. Ask the user to do it by hand.

## Text entry

- Tap the field, then `run keyboard.py --type "text"`.
- `keyboard.py --dismiss` presses return. It does not tap outside the field, and on a
  form return can submit.
- The keyboard may be up although a screenshot does not show it, and then it takes taps
  in the lower half of the screen. Dismiss it after typing, before a tap below the field.

## When taps or the tree fail

| What you see | What to do |
| --- | --- |
| No device booted | `boot`. An idle shutdown is the usual cause. |
| Something that needs Siri, the App Store, Health, Mail or Wallet does nothing | The config may turn unused iOS services off. `boot --restart --all-services` turns them on until the next cold boot. |
| "Failed to tap" on every control | `boot --restart`: it shuts the device down and connects a new `idb_companion`. It is refused while another holder has the lease. |
| "0 elements" over a screen with content | A stale `idb_companion`. Check that `who` prints `free` or names your holder, then `boot --restart`. |
| A read times out just after a boot | The device is still starting its services. Wait, then retry. |
| `open -a Simulator` fails | Xcode 27 has no `Simulator.app`, and the scripts need no window. To watch, open `/Applications/Xcode.app/Contents/Applications/DeviceHub.app` on the host. |

## Files on the host

- `run` writes its files to a run folder on the host, `<holder>/.sim-artifacts/<run id>/`,
  and lists them after "Artifacts:". `{art}` in an argument is that folder. Quote it as
  `'{art}'`: zsh reads `{name}>file` as its own syntax.
- Paths in `run` output are on the host. `screenshot` alone copies its file back.
  `pull <path> [dir]` copies any other file (absolute, or relative to the holder) and
  prints the local path. Local copies go under `${SIM_LOCAL_DIR:-$TMPDIR/sim-remote}`.
- Over SSH, run folders older than 7 days in your holder are removed on the next
  `run`, `screenshot`, `openurl` or `boot`. Without `SIM_HOST` they land in the project's
  own `.sim-artifacts/`; add it to `.gitignore`.
- `install <app-path>` takes a `.app` path on the host.

## Scripts (`run <name>`)

Each takes `--help`. All but `simctl_erase.py` find the device themselves.

- `screen_mapper.py`: elements on screen. `--frames` adds x/y/w/h in points; `--json`, `--hints`, `--verbose`.
- `navigator.py`: find and tap. `--find-text`, `--find-exact`, `--find-type`, `--find-id`, `--index`, `--tap`, `--force`, `--tap-at X,Y`, `--tap-count N`, `--enter-text`, `--list`.
- `gesture.py`: `--scroll up|down` (`--scroll-amount`), `--swipe`, `--swipe-from`/`--swipe-to`, `--long-press X,Y --duration S`, `--refresh`. No pinch.
- `keyboard.py`: `--type TEXT` (`--slow`), `--key return|delete|tab`, `--key-sequence`, `--count`, `--clear`, `--dismiss`, `--button home|lock|...`.
- `app_launcher.py`: `--launch`, `--terminate`, `--restart`, `--install`, `--uninstall`, `--open-url`, `--state` (each takes a bundle id or path), `--list [--filter SUBSTR]`.
- `crop.py --region "Y H"`: one band at full resolution, in points (`--x`, `--w`). Cheaper than a `full` screenshot for a hairline. Pass `-o '{art}/crop.png'`, then `pull` it.
- `layout_probe.py capture -o '{art}/before.json'`, then `layout_probe.py diff <that path> --live`: which elements moved, appeared or went. Exits non-zero past `--threshold` (default 1 px).
- `accessibility_audit.py`: missing labels and small targets.
- `log_monitor.py --app NAME --duration 30s`: the app's log. For longer than 60 s, set `SIM_TIMEOUT`.
- `video_capture.py start -o '{art}/x.mov'`, then `stop`; `extract` makes frames (needs ffmpeg).
- `visual_diff.py A.png B.png --output '{art}'`: pixel difference of two images (needs Pillow).
- `app_state_capture.py --app-bundle-id ID --output '{art}'`: screenshot, tree and recent log together.
- `simctl_erase.py --udid UDID`: factory-resets a device, which has to be shut down first. Ask the user first, and never pass `--all`: it resets every simulator on the Mac.
- `sim_health_check.sh`: checks Xcode, simctl, idb and Python, that a device is booted, and that idb can send a tap (one tap at the top-left corner).

## Known limits

- An idle shutdown may leave no device booted: run `boot`. A check that waits
  takes a `claim`, which the shutdown never crosses.
- Screenshots never show the Dynamic Island.
- **Tap retries.** If `--tap-at` misses, stop after 6 screenshots for that one
  interaction and report. Do not chain workarounds.

## Project facts live in the project

Bundle ids, preview URLs and an app's quirks belong in that project's own skill or
`CLAUDE.md`, not here. This skill has only what is true for every project.
