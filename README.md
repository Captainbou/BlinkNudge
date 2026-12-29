# BlinkNudge

A small macOS menu bar app that reminds you to blink.

Every couple of minutes an eye appears near the top of your screen, blinks twice and fades away. It never takes focus and clicks pass straight through it, so you can keep working.

## Install

You need macOS 13 or later and Apple's command line tools (`xcode-select --install`).

Download or clone this repository, open its folder in Terminal and run:

```bash
bash build.sh
```

The script compiles the app, copies it to Applications and opens it. If you can't write to `/Applications`, it uses `~/Applications` instead. Look for the eye in your menu bar, then choose **Blink Now** to try it.

## Options

Everything is in the menu bar menu.

| Option | What it does | Default |
| --- | --- | --- |
| Remind Me Every | 20 seconds to 20 minutes | 2 minutes |
| Style | A small eye, or full-screen eyelids that briefly dim the screen | Small Eye |
| Pause | For 30 minutes, for 1 hour, or until you resume | |
| Play Sound | Plays a soft sound with each reminder | Off |
| Skip When I'm Away | Skips reminders after 5 minutes without mouse or keyboard input | On |
| Open at Login | Starts the app when you log in | Off |

Reminders also stop while the screen is asleep or locked. If you have Reduce Motion turned on in macOS, the app shows a closed eye that fades in and out instead of the animation.

If you watch long videos, turn off **Skip When I'm Away** so the reminders keep coming.

## Privacy

BlinkNudge makes no network connections and collects nothing. It checks how long ago you last used the mouse or keyboard, but not what you typed or clicked.

## Uninstall

Turn off **Open at Login**, quit the app from its menu, then move `BlinkNudge.app` to the Trash.

## Project files

- `BlinkNudge.swift`: the whole app, in SwiftUI and AppKit
- `build.sh`: compiles, signs for local use and installs the app
- `Info.plist` and `AppIcon.icns`: app details and icon
