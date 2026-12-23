# MacAwake

A macOS menu bar app and iPhone web app for a laptop that stays awake with the lid closed.

## What it does

- Shows CPU temperature, battery temperature and battery charge in the menu bar and on the iPhone.
- Wake mode: keeps the Mac awake with the lid closed, including on battery (it runs pmset disablesleep). It is on by default: the app turns it on at launch and turns it back on if something else turns it off. Turn it off from the menu or the iPhone and it stays off, across restarts, until you turn it on again.
- Sleep Now: turns wake mode off and puts the Mac to sleep, from the menu or the iPhone. Wake mode comes back on by itself when the Mac wakes.
- Log: every event goes to ~/Library/Logs/MacAwake/macawake.log (menu: Open Log). See Log below.
- Start and quit apps from the iPhone, from a list you keep on the Mac (see Apps list below).
- Alerts to the iPhone (web push) when the battery goes above a temperature limit you set (122°F by default, repeated every 30 minutes while it stays hot), or battery charge drops to a low or critical level.
- Optional safety: when the battery stays at 131°F or higher for 2 minutes, turns wake mode off and sleeps the Mac, lid open or closed. When charge is critical (5% by default), turns wake mode off, and sleeps the Mac if the lid is closed. Wake mode returns once the battery is under 122°F and is charging or above critical.
- CPU temperature is shown but never triggers an alert or sleep. Apple Silicon runs near 212°F under sustained load and slows itself down to stay safe; the battery is the part that heat damages.
- Alerts that can't be sent because the Mac has no internet are retried for an hour.

## How it works

- The Mac app runs a small web server on 127.0.0.1:8788 and publishes it with tailscale serve at https://<mac name>.<tailnet>.ts.net:10000. This is tailnet only, not Funnel.
- The server accepts only requests that Tailscale marks as coming from your own Tailscale login.
- The iPhone web app is added to the Home Screen. iOS allows web push only for Home Screen apps.
- The Mac sends web push directly to Apple's push service (VAPID and aes128gcm). No cloud service is involved. The VAPID key and subscriptions are stored in ~/Library/Application Support/MacAwake.
- Temperatures come from the HID temperature sensors on Apple Silicon, which is an undocumented API. If a future macOS removes it, temperatures show n/a and everything else keeps working.

## Log

~/Library/Logs/MacAwake/macawake.log has one line per event, with a category in brackets. At 2 MB it rolls to macawake.1.log, up to macawake.5.log.

- app: start, quit, launch at login.
- wake: every change to wake mode with its source (default, re-armed, menu, iPhone, safety, quit) and whether pmset applied it, plus changes made outside the app.
- sleep and power: Sleep Now, system sleep and wake, display sleep and wake, lid open and close, plug in and unplug, charging.
- sensors: CPU and battery temperature, charge, power source, lid and wake mode at launch, around sleep and wake, and every 5 minutes.
- alert and push: alerts fired, and whether the push service delivered them.
- http: every iPhone request except asset loads and repeated status polls, with the Tailscale login and status code.
- apps, settings, tailscale: app starts and quits, alert setting changes, publish failures.

history.csv in the same folder has one line a minute for tuning the limits: CPU, battery and SSD temperature, charge, battery watts (negative is discharging), lid, wake mode, macOS thermal state, load, the busiest process by name, battery cycles and full-charge capacity. It keeps about six months.

If the Mac slept and you don't know why, compare this log with pmset -g log for the same time.

## Apps list

The iPhone can start and quit only the apps listed in ~/Library/Application Support/MacAwake/apps.json. It sends the app's name, never a path or command. Edit the file from the menu bar item (Apps, Edit apps.json). Changes apply without restarting.

```json
{
  "apps": [
    {
      "name": "Notes",
      "launch": "/System/Applications/Notes.app",
      "match": { "prefix": "/System/Applications/Notes.app/Contents/MacOS/Notes" }
    }
  ]
}
```

- launch is opened with /usr/bin/open. A leading ~ is expanded.
- match decides whether the app is running: a process whose command line starts with prefix, contains contains (optional), and doesn't contain notContains (optional). Use contains and notContains to tell apart two copies of one app that run with different --user-data-dir values.
- args (optional) opens the app with open -n and these arguments, and every Start opens a new window. Use it for Chrome profiles: "args": ["--profile-directory=Profile 1"]. Chrome runs all profiles in one process, so add "startOnly": true to hide Quit on those rows; the dot shows whether Chrome as a whole is running, and the button reads Open.
- Apps start in your logged-in session, so the Mac must be awake. Quitting asks the app to quit normally.

## Limits

- Alerts need the Mac to have internet. With no Wi-Fi and no hotspot, the Mac can't reach Apple's push service, and an iPhone web app can't use Bluetooth. The Mac still turns wake mode off on its own at a critical alert.
- The iPhone can't wake a sleeping Mac.
- Controlling the Mac from the iPhone needs Tailscale connected on the iPhone.

## Requirements

- macOS 13 or later on a Mac laptop, with Tailscale installed and signed in. HTTPS certificates must be enabled for the tailnet.
- iOS 16.4 or later on the iPhone, with Tailscale.

## Install from the installer

1. Download MacAwake-<version>.pkg from the latest release page.
2. Double-click it. The installer isn't signed with a paid Apple Developer ID, so macOS blocks it the first time. Click Done, open System Settings, Privacy & Security, scroll down, and click Open Anyway next to the MacAwake message. Enter your password when asked.
3. Follow the installer. It asks for an administrator password to add the sudoers rule described below, then starts the app.

## Build from source

```bash
./build.sh            # build into build/
./build.sh package    # build and create build/MacAwake-<version>.pkg
```

Signing uses the "Kimberly Coy Code Signing" certificate if it exists in the login keychain, and macOS may ask once to allow access to it. Use SIGN_IDENTITY=none for an ad hoc build.

Install from the pkg. The installer adds /etc/sudoers.d/macawake, which lets your user run exactly these two commands without a password:

- /usr/bin/pmset -a disablesleep 0
- /usr/bin/pmset -a disablesleep 1

Without that rule, wake mode shows as unavailable.

Run the alert tests with ./test.sh.

## Set up the iPhone

1. Open the link from the menu bar item (Copy iPhone Link) in Safari on the iPhone, with Tailscale on.
2. Share, then Add to Home Screen.
3. Open MacAwake from the Home Screen, tap Turn on notifications, and allow them.
4. Tap Send a test alert.

The first request to the link can take up to a minute while Tailscale gets the HTTPS certificate.

## Uninstall

1. Quit MacAwake and move it from Applications to the Trash.
2. Run sudo rm /etc/sudoers.d/macawake.
3. Run tailscale serve --https=10000 off.

## License

Copyright (C) 2026 Kimberly Coy. GNU General Public License version 3 or later. See LICENSE.
