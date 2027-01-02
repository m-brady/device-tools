---
name: android-emulator-shared
description: 'Drive or look at an Android app from any project: build and install it, tap and type by label, scroll, take a screenshot, read positions, dark mode, text size, rotation, and hold or release the device. One Android emulator is shared by every project and agent session, so every call goes through `emu`. It also drives an Android phone on USB.'
---

# The shared Android emulator

One Android phone (411 by 914 dp) runs without a window, on this Mac or on another one over
SSH. `emu` picks the right one, takes a lock (one call at a time) and keeps a lease (one
holder across calls).

```bash
~/Code/device-tools/bin/emu boot             # about 30 s, or does nothing
~/Code/device-tools/bin/emu build            # build, install, relaunch
~/Code/device-tools/bin/emu ui               # what is on screen, in dp
~/Code/device-tools/bin/emu tap History      # by label
~/Code/device-tools/bin/emu screenshot       # prints a PNG path; Read it
~/Code/device-tools/bin/emu release          # the last step of every check
```

- Run it from inside the project: its checkout or worktree is the holder. With no arguments
  it prints every command.
- Never raw `adb` or `emulator`: `emu` asks the emulator its name first, so it cannot drive
  another one, and it takes the lock and the lease. `emu adb <args>` runs any adb command.
- `build` and `launch` need a `.device-tools` file at the project's root. If there is none,
  write it (the README's "A project's file" has the four keys) and tell the user.

## One holder at a time

- `build` and `install` hold the emulator for 10 minutes, and each later call renews that.
- `claim <minutes> "<reason>"` before a check that waits for a person or changes a setting.
- `release` as the last step of every check. A lease also ends by itself.
- A call that exits 3 names the holder. Wait with `claim --wait <minutes> "<reason>"` as a
  background command: it takes its place in line and exits 0 once the device is yours. Never a
  loop of your own, and never remove the lease.
- Go on only when the claim worked: `emu claim … || exit`, with no pipe after it. A call needs no
  lease on a free emulator, so a script that runs on can drive someone else's build.

## Finding and tapping

- Read `ui` first, and take a screenshot only to judge looks. Each line is `x,y
  width x height` in dp, then the kind, the `"label"`, the `#tag` and its state. `(text)` is
  the text inside an element with no label of its own. Layout check: save `ui` before and
  after, then `diff`.
- `tap <label>` ignores case and prefers a whole label to part of one. It refuses plain text
  and disabled controls, and lists the matches when there are several: pick with `--index`.
- `tap --id <tag>` uses a resource id. Compose shows a `testTag` as one only when the app sets
  `testTagsAsResourceId`.
- Reading the screen takes about 3 seconds and fails while something keeps moving. Then take
  a screenshot and use `tap --at X,Y` (in dp: a half-size screenshot's pixels times 0.76).
- `type` goes to the focused field, so tap the field first. Plain ASCII only. `ui` prints
  `keyboard up` while the keyboard covers the lower part; `key back` closes it.
- `ui` and a tap by label or `--id` wait for the screen to settle, so they need no `sleep` before
  them. `screenshot`, `type`, `key`, `tap --at` and raw `adb` do not wait.
- Join the steps of a flow with `&&`, so that it stops at a tap that missed, and quiet a tap with
  `> /dev/null`: a pipe hides that it failed. A miss lists what can be tapped.
- `scroll down` shows what is below. It swipes at portrait positions; in landscape use
  `adb shell input swipe`.

## Recipes

Put a setting back before you release.

| To check | Run after `emu` |
| --- | --- |
| Dark mode | `adb shell cmd uimode night yes`, then `no` |
| Text at 200% | `adb shell settings put system font_scale 2.0`, then `1.0` |
| Landscape | `adb shell cmd window user-rotation lock 1`, then `lock 0` and `free` |
| A first launch | `adb shell pm clear <app id>`, then `launch` |
| A file on the device | `push <file> /sdcard/Download/`; read one with `adb exec-out cat <path>` |
| Recent log | `adb logcat -d -t 500`. Always with `-d`: a call stops after 2 minutes |

`INSTALL_FAILED_UPDATE_INCOMPATIBLE` means a build signed on another Mac is installed:
`adb uninstall <app id>`, then build again.

## A real phone

`emu --phone <command>` drives the one Android phone on this Mac's USB, with a lock and a
lease of its own. Use it for what an emulator cannot show, such as lag. It can hold a
person's real data: look around freely, but ask before a check that writes to the app, and
never uninstall or clear one to get past an error.
