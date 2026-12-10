#!/bin/bash
#
# start-kid-mode.sh — lock this Mac down to Google Chrome + an allowlist of web pages.
#
#   ./start-kid-mode.sh                 # use ./allowed-sites.txt
#   ./start-kid-mode.sh my-sites.txt    # use another list
#   ./start-kid-mode.sh -y              # don't ask for confirmation
#   ./start-kid-mode.sh --print-policy  # only print the Chrome policy it would install
#
# What it does:
#   1. Installs a Chrome policy: every URL is blocked except the ones in the list
#      (plus: no incognito, no guest/new profiles, no DevTools, no downloads;
#      already-installed extensions keep working).
#   2. Installs a root LaunchDaemon that force-quits every app except Chrome, once a second.
#      It survives logout/reboot and the kid cannot stop it without an admin password.
#   3. Puts "Exit Kid Mode.app" in /Applications: it asks for the Mac password and
#      runs stop-kid-mode.sh.
#
# Run it again any time (e.g. after editing allowed-sites.txt) — it is idempotent.

set -euo pipefail

# ---------------------------------------------------------------- settings
INSTALL_DIR="/usr/local/kid-mode"
DAEMON_LABEL="com.local.kid-mode.watcher"
DAEMON_PLIST="/Library/LaunchDaemons/${DAEMON_LABEL}.plist"
UNLOCK_APP="/Applications/Exit Kid Mode.app"
MANAGED_DIR="/Library/Managed Preferences"
CHROME_DOMAIN="com.google.Chrome"
LOG_FILE="/var/log/kid-mode.log"

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(dirname "$SCRIPT_PATH")"

# ---------------------------------------------------------------- args
ASSUME_YES=0
PRINT_ONLY=0
SITES_FILE="$SCRIPT_DIR/allowed-sites.txt"
for arg in "$@"; do
  case "$arg" in
    -y|--yes) ASSUME_YES=1 ;;
    --print-policy) PRINT_ONLY=1 ;;
    -h|--help) sed -n '2,20p' "$SCRIPT_PATH"; exit 0 ;;
    -*) echo "Unknown option: $arg" >&2; exit 2 ;;
    *) SITES_FILE="$(cd "$(dirname "$arg")" && pwd)/$(basename "$arg")" ;;
  esac
done

die() { echo "Error: $*" >&2; exit 1; }

# ---------------------------------------------------------------- read the allowlist
[[ -f "$SITES_FILE" ]] || die "allowlist not found: $SITES_FILE"

URLS=()
LABELS=()
EXTRA_APPS=()
while IFS= read -r line || [[ -n "$line" ]]; do
  line="${line#"${line%%[![:space:]]*}"}"          # trim leading space
  [[ -z "$line" || "$line" == \#* ]] && continue
  if [[ "$line" == app:* ]]; then                 # "app: /Applications/Foo.app"
    app="${line#app:}"; app="${app#"${app%%[![:space:]]*}"}"; app="${app%"${app##*[![:space:]]}"}"
    EXTRA_APPS+=("${app%/}")
    continue
  fi
  url="${line%%[[:space:]]*}"
  label="${line#"$url"}"
  label="${label#"${label%%[![:space:]]*}"}"
  [[ "$url" =~ ^https?:// ]] || die "not an http(s) URL in $SITES_FILE: $url"
  URLS+=("$url")
  LABELS+=("${label:-$url}")
done < "$SITES_FILE"
(( ${#URLS[@]} > 0 )) || die "no URLs in $SITES_FILE"

# Turn a URL into a Chrome URL-filter pattern:
# drop #fragment, drop a trailing "/" on the path so it prefix-matches with or without it.
to_pattern() {
  local u="${1%%#*}" base query=""
  base="${u%%\?*}"
  [[ "$u" == *\?* ]] && query="?${u#*\?}"
  base="${base%/}"
  printf '%s%s' "$base" "$query"
}

xml() {  # XML-escape
  local s="$1"
  s="${s//&/&amp;}"; s="${s//</&lt;}"; s="${s//>/&gt;}"; s="${s//\"/&quot;}"
  printf '%s' "$s"
}

# ---------------------------------------------------------------- build the Chrome policy
build_policy() {
  local i
  cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>URLBlocklist</key>
  <array>
    <string>*</string>
    <string>chrome://*</string>
    <string>file://*</string>
    <string>javascript://*</string>
  </array>
  <key>URLAllowlist</key>
  <array>
    <string>about:blank</string>
    <string>chrome://policy</string>
    <string>chrome-extension://*</string>
EOF
  for i in "${!URLS[@]}"; do
    printf '    <string>%s</string>\n' "$(xml "$(to_pattern "${URLS[$i]}")")"
  done
  cat <<'EOF'
  </array>
  <key>IncognitoModeAvailability</key>  <integer>1</integer>
  <key>BrowserGuestModeEnabled</key>    <false/>
  <key>BrowserAddPersonEnabled</key>    <false/>
  <key>DeveloperToolsAvailability</key> <integer>2</integer>
  <key>DownloadRestrictions</key>       <integer>3</integer>
  <key>BookmarkBarEnabled</key>         <true/>
  <key>ShowHomeButton</key>             <true/>
  <key>HomepageIsNewTabPage</key>       <false/>
EOF
  printf '  <key>HomepageLocation</key> <string>%s</string>\n' "$(xml "${URLS[0]}")"
  printf '  <key>RestoreOnStartup</key> <integer>4</integer>\n'
  printf '  <key>RestoreOnStartupURLs</key>\n  <array>\n'
  for i in "${!URLS[@]}"; do
    printf '    <string>%s</string>\n' "$(xml "${URLS[$i]}")"
  done
  printf '  </array>\n'
  printf '  <key>ManagedBookmarks</key>\n  <array>\n'
  printf '    <dict><key>toplevel_name</key><string>Kid Mode</string></dict>\n'
  for i in "${!URLS[@]}"; do
    printf '    <dict><key>name</key><string>%s</string><key>url</key><string>%s</string></dict>\n' \
      "$(xml "${LABELS[$i]}")" "$(xml "${URLS[$i]}")"
  done
  printf '  </array>\n</dict>\n</plist>\n'
}

POLICY_TMP="$(mktemp "${TMPDIR:-/tmp}/kid-mode-policy.XXXXXX")"
trap 'rm -f "$POLICY_TMP"' EXIT
build_policy > "$POLICY_TMP"
plutil -lint -s "$POLICY_TMP" >/dev/null || die "generated Chrome policy is not a valid plist"

if (( PRINT_ONLY )); then
  cat "$POLICY_TMP"
  exit 0
fi

# ---------------------------------------------------------------- need root from here on
if [[ $EUID -ne 0 ]]; then
  echo "Administrator rights are needed — you may be asked for your Mac password."
  rm -f "$POLICY_TMP"
  exec sudo /bin/bash "$SCRIPT_PATH" "$@"
fi

# Find Chrome
CHROME_APP=""
for c in "/Applications/Google Chrome.app" /Users/*/Applications/"Google Chrome.app"; do
  [[ -d "$c" ]] && { CHROME_APP="$c"; break; }
done
[[ -n "$CHROME_APP" ]] || die "Google Chrome is not installed."

CONSOLE_USER="$(stat -f%Su /dev/console)"
CONSOLE_UID="$(id -u "$CONSOLE_USER" 2>/dev/null || echo "")"
[[ -f "$SCRIPT_DIR/stop-kid-mode.sh" ]] || die "stop-kid-mode.sh must be next to this script."

echo "Kid Mode will allow only Google Chrome and these pages:"
for i in "${!URLS[@]}"; do echo "   • ${URLS[$i]}"; done
if (( ${#EXTRA_APPS[@]} )); then
  echo "Extra apps that stay allowed:"
  for a in "${EXTRA_APPS[@]}"; do
    echo "   • $a"; [[ -d "$a" ]] || echo "     (warning: not found)"
  done
fi
echo
echo "ALL OTHER APPS (Terminal, VS Code, Safari, Roblox, ...) WILL BE FORCE-QUIT."
echo "Unsaved work in them will be lost. To exit later: open \"Exit Kid Mode\" in /Applications."
if (( ! ASSUME_YES )); then
  read -r -p "Continue? [y/N] " ans
  [[ "$ans" == [yY]* ]] || { echo "Cancelled."; exit 0; }
fi

# ---------------------------------------------------------------- install files
mkdir -p "$INSTALL_DIR/backup"
chown -R root:wheel "$INSTALL_DIR"
chmod 755 "$INSTALL_DIR"

install -m 644 -o root -g wheel "$POLICY_TMP" "$INSTALL_DIR/chrome-policy.plist"
install -m 755 -o root -g wheel "$SCRIPT_DIR/stop-kid-mode.sh" "$INSTALL_DIR/stop-kid-mode.sh"

{
  printf 'CHROME_APP=%q\n' "$CHROME_APP"
  printf 'UNLOCK_APP=%q\n' "$UNLOCK_APP"
  printf 'EXTRA_APPS=('; for a in ${EXTRA_APPS[@]+"${EXTRA_APPS[@]}"}; do printf ' %q' "$a"; done; printf ' )\n'
  printf 'MANAGED_DIR=%q\n' "$MANAGED_DIR"
  printf 'CHROME_DOMAIN=%q\n' "$CHROME_DOMAIN"
  printf 'POLICY_SRC=%q\n' "$INSTALL_DIR/chrome-policy.plist"
  printf 'LOG_FILE=%q\n' "$LOG_FILE"
} > "$INSTALL_DIR/settings.env"
chmod 644 "$INSTALL_DIR/settings.env"

# The watcher: re-applies the Chrome policy if it disappears, kills non-allowed apps.
cat > "$INSTALL_DIR/watcher.sh" <<'WATCHER'
#!/bin/bash
# Kid Mode watcher — runs as root via launchd. Do not run by hand.
source /usr/local/kid-mode/settings.env

log() { echo "$(date '+%F %T') $*" >> "$LOG_FILE"; }

ensure_policy() {
  local changed=0 dst
  for dst in "$MANAGED_DIR/$CHROME_DOMAIN.plist" "$MANAGED_DIR"/*/"$CHROME_DOMAIN.plist"; do
    [[ "$dst" == *"/*/"* ]] && continue
    if ! cmp -s "$POLICY_SRC" "$dst"; then
      mkdir -p "$(dirname "$dst")"
      install -m 644 -o root -g wheel "$POLICY_SRC" "$dst" && changed=1
    fi
  done
  (( changed )) && { killall cfprefsd 2>/dev/null; log "re-applied Chrome policy"; }
}

is_allowed() {
  local a
  for a in ${EXTRA_APPS[@]+"${EXTRA_APPS[@]}"}; do [[ "$1" == "$a"/* ]] && return 0; done
  case "$1" in
    *.appex/*)                                    return 0 ;;  # widgets / extensions (can't open apps)
    "$CHROME_APP"/*|"$UNLOCK_APP"/*)              return 0 ;;  # Chrome + its helpers, unlock app
    /System/Library/CoreServices/Applications/*)  return 1 ;;  # Screen Sharing, Archive Utility...
    /System/Library/*|/Library/Apple/*|"/Library/Input Methods/"*|/usr/*|/bin/*|/sbin/*)
                                                  return 0 ;;  # Finder, Dock, login, password dialog, IMEs
  esac
  return 1
}

sleep 3   # give start-kid-mode.sh a moment to finish
log "watcher started"
tick=0
while true; do
  (( tick++ % 5 == 0 )) && ensure_policy
  while read -r pid uid path; do
    [[ "$uid" =~ ^[0-9]+$ ]] || continue
    (( uid >= 500 && uid < 100000 )) || continue   # real user accounts only
    [[ "$path" == *.app/* ]] || continue           # only things that live inside an app bundle
    is_allowed "$path" && continue
    kill -9 "$pid" 2>/dev/null && log "blocked: $path"
  done < <(ps -axo pid=,uid=,comm=)
  sleep 1
done
WATCHER
chown root:wheel "$INSTALL_DIR/watcher.sh"
chmod 755 "$INSTALL_DIR/watcher.sh"
date > "$INSTALL_DIR/active"

# ---------------------------------------------------------------- Chrome policy
mkdir -p "$MANAGED_DIR"
targets=("$MANAGED_DIR/$CHROME_DOMAIN.plist")
[[ -n "$CONSOLE_UID" && "$CONSOLE_USER" != "root" ]] && targets+=("$MANAGED_DIR/$CONSOLE_USER/$CHROME_DOMAIN.plist")
for dst in "${targets[@]}"; do
  # keep a one-time backup of any pre-existing (non-Kid-Mode) policy
  bk="$INSTALL_DIR/backup/$(echo "${dst#"$MANAGED_DIR"/}" | tr '/' '_')"
  if [[ -f "$dst" && ! -f "$bk" ]] && ! plutil -p "$dst" 2>/dev/null | grep -q '"Kid Mode"'; then
    cp -p "$dst" "$bk"
  fi
  mkdir -p "$(dirname "$dst")"
  install -m 644 -o root -g wheel "$INSTALL_DIR/chrome-policy.plist" "$dst"
done
killall cfprefsd 2>/dev/null || true

# ---------------------------------------------------------------- unlock app
rm -rf "$UNLOCK_APP"
osacompile -o "$UNLOCK_APP" \
  -e 'try' \
  -e '  do shell script "/bin/bash /usr/local/kid-mode/stop-kid-mode.sh --from-app" with prompt "Enter the Mac password to exit Kid Mode." with administrator privileges' \
  -e '  display dialog "Kid Mode is off. The Mac is back to normal." buttons {"OK"} default button 1 with icon note' \
  -e 'on error errMsg number errNum' \
  -e '  if errNum is not -128 then display dialog "Could not exit Kid Mode: " & errMsg buttons {"OK"} default button 1 with icon stop' \
  -e 'end try'
chown -R root:wheel "$UNLOCK_APP"
chmod -R go-w "$UNLOCK_APP"

# ---------------------------------------------------------------- restart Chrome with the policy
pkill -x "Google Chrome" 2>/dev/null || true
for _ in {1..20}; do pgrep -x "Google Chrome" >/dev/null || break; sleep 0.5; done
pkill -9 -x "Google Chrome" 2>/dev/null || true
if [[ -n "$CONSOLE_UID" && "$CONSOLE_USER" != "root" ]]; then
  launchctl asuser "$CONSOLE_UID" sudo -u "$CONSOLE_USER" open -a "$CHROME_APP" || true
fi

# ---------------------------------------------------------------- start the watcher (last!)
cat > "$DAEMON_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>             <string>${DAEMON_LABEL}</string>
  <key>ProgramArguments</key>  <array><string>/bin/bash</string><string>${INSTALL_DIR}/watcher.sh</string></array>
  <key>RunAtLoad</key>         <true/>
  <key>KeepAlive</key>         <true/>
</dict>
</plist>
EOF
chown root:wheel "$DAEMON_PLIST"
chmod 644 "$DAEMON_PLIST"

echo
echo "✅ Kid Mode is ON. This terminal will close in a few seconds."
echo "   To turn it off: open \"Exit Kid Mode\" (in /Applications, or via Finder) and enter the Mac password."
launchctl bootout system "$DAEMON_PLIST" 2>/dev/null || true
launchctl bootstrap system "$DAEMON_PLIST"
