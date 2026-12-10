# Kid Mode for macOS

Locks the Mac to **Google Chrome only**, and Chrome to **only the pages you list**
(e.g. piano lesson videos). Turning it off requires the Mac password.

| File | What it does |
|---|---|
| `allowed-sites.txt` | The pages the kid may open (and optional extra apps). Edit this. |
| `start-kid-mode.sh` | Turns Kid Mode **on** |
| `stop-kid-mode.sh`  | Turns Kid Mode **off** (always asks for the password) |

## Use

```bash
# 1. edit the list
open -e allowed-sites.txt

# 2. turn on (save your work first: every other app is force-quit, Terminal included)
./start-kid-mode.sh

# 3. turn off: open "Exit Kid Mode" from /Applications (Finder or Spotlight)
#    and enter the Mac password.
#    Terminal works too, when it isn't blocked:  ./stop-kid-mode.sh
```

`./start-kid-mode.sh --print-policy` shows the Chrome policy without changing anything.
To change the list while Kid Mode is on: turn it off, edit, then turn it on again.

## How it works

- **Websites:** a Chrome policy written to `/Library/Managed Preferences/com.google.Chrome.plist`:
  `URLBlocklist = *` plus `URLAllowlist` = your pages. It also turns off incognito, guest and
  new profiles, DevTools and downloads, and adds your pages as startup tabs and
  bookmarks. Extensions you already installed keep working. New ones can't be
  installed while Kid Mode is on, because the Chrome Web Store is blocked.
- **Apps:** a root LaunchDaemon (`com.local.kid-mode.watcher`) checks once a second and
  force-quits any app that isn't Chrome (or `Exit Kid Mode`, or an `app:` line in the config).
  System parts (Finder, Dock, menu bar, password dialogs, input methods) are left alone.
  It also puts the Chrome policy back if it's removed. It keeps running after logout and
  reboot. Log: `/var/log/kid-mode.log`.
- **Unlock:** everything is owned by root, so undoing it needs an admin password.

## Things to know

- **Check the policy once.** In Chrome, open `chrome://policy`: `URLBlocklist` and
  `URLAllowlist` should be listed. On a Mac without MDM, Chrome normally honors this file.
- **Clicking inside a video site.** YouTube and Bilibili change pages without a full reload,
  so clicking a recommended video on the page may still play. Typing a URL, reloading, or
  opening a new tab is blocked. For a tighter lock, list the player-only URL instead:
  `https://www.youtube.com/embed/<id>` or `https://player.bilibili.com/player.html?bvid=<BV id>`.
  Some videos don't allow embedding.
- **VPN:** if YouTube needs a VPN app, allow it with a line like `app: /Applications/Astrill.app`.
- The kid shouldn't know the Mac password. Using a separate standard (non-admin) account
  for the kid is even safer.
