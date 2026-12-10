#!/bin/bash
#
# stop-kid-mode.sh — turn Kid Mode off and put the Mac back to normal.
#
# Always asks for the Mac (administrator) password, even if sudo was used recently.
# While Kid Mode is on, Terminal is blocked, so the usual way to run this is the
# "Exit Kid Mode" app in /Applications, which shows the macOS password prompt.

set -uo pipefail

INSTALL_DIR="/usr/local/kid-mode"
DAEMON_LABEL="com.local.kid-mode.watcher"
DAEMON_PLIST="/Library/LaunchDaemons/${DAEMON_LABEL}.plist"
UNLOCK_APP="/Applications/Exit Kid Mode.app"
MANAGED_DIR="/Library/Managed Preferences"
CHROME_DOMAIN="com.google.Chrome"

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"

if [[ $EUID -ne 0 ]]; then
  echo "Enter the Mac password to turn Kid Mode off."
  # -k: ignore any cached sudo credentials, so the password is always required
  exec sudo -k /bin/bash "$SCRIPT_PATH" "$@"
fi

FROM_APP=0
[[ "${1:-}" == "--from-app" ]] && FROM_APP=1

say() { (( FROM_APP )) || echo "$@"; }

# 1. Stop the app-blocking watcher
launchctl bootout system "$DAEMON_PLIST" 2>/dev/null \
  || launchctl bootout "system/$DAEMON_LABEL" 2>/dev/null || true
rm -f "$DAEMON_PLIST"
pkill -f "$INSTALL_DIR/watcher.sh" 2>/dev/null || true
say "• App blocking stopped"

# 2. Remove the Chrome policy (only files Kid Mode wrote), restore any earlier ones
for f in "$MANAGED_DIR/$CHROME_DOMAIN.plist" "$MANAGED_DIR"/*/"$CHROME_DOMAIN.plist"; do
  [[ -f "$f" ]] || continue
  plutil -p "$f" 2>/dev/null | grep -q '"Kid Mode"' && rm -f "$f"
done
if [[ -d "$INSTALL_DIR/backup" ]]; then
  for bk in "$INSTALL_DIR/backup"/*; do
    [[ -f "$bk" ]] || continue
    rel="$(basename "$bk" | tr '_' '/')"      # e.g. alex/com.google.Chrome.plist
    mkdir -p "$(dirname "$MANAGED_DIR/$rel")"
    cp -p "$bk" "$MANAGED_DIR/$rel"
  done
fi
killall cfprefsd 2>/dev/null || true
say "• Chrome website restrictions removed"

# 3. Remove the unlock app and installed files
rm -rf "$UNLOCK_APP"
rm -rf "$INSTALL_DIR"

# 4. Restart Chrome so it drops the old policy
CONSOLE_USER="$(stat -f%Su /dev/console)"
CONSOLE_UID="$(id -u "$CONSOLE_USER" 2>/dev/null || echo "")"
if pgrep -x "Google Chrome" >/dev/null; then
  pkill -x "Google Chrome" 2>/dev/null
  for _ in {1..20}; do pgrep -x "Google Chrome" >/dev/null || break; sleep 0.5; done
  pkill -9 -x "Google Chrome" 2>/dev/null || true
  if [[ -n "$CONSOLE_UID" && "$CONSOLE_USER" != "root" ]]; then
    launchctl asuser "$CONSOLE_UID" sudo -u "$CONSOLE_USER" open -a "Google Chrome" 2>/dev/null || true
  fi
fi

say "✅ Kid Mode is OFF. The Mac is back to normal."
exit 0
