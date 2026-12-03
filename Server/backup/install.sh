#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
support="$HOME/Library/Application Support/sugarbar-server"
agent="$HOME/Library/LaunchAgents/com.sugarbar.server-backup.plist"

# launchd may not read ~/Downloads, ~/Desktop or ~/Documents, so gcloud has to come from Homebrew.
[[ -x /opt/homebrew/bin/gcloud ]] || { echo "Install gcloud first: brew install --cask gcloud-cli" >&2; exit 1; }
[[ -x /opt/homebrew/opt/postgresql@17/bin/pg_dump ]] || { echo "Install the Postgres 17 client first: brew install postgresql@17" >&2; exit 1; }

mkdir -p "$support"
install -m 755 "$here/backup.sh" "$support/backup.sh"
install -m 644 "$here/../certs/supabase-root-2021.crt" "$support/supabase-root-2021.crt"
sed -e "s|__SCRIPT__|$support/backup.sh|" -e "s|__HOME__|$HOME|g" \
    "$here/com.sugarbar.server-backup.plist" > "$agent"
plutil -lint "$agent" >/dev/null

launchctl bootout "gui/$(id -u)/com.sugarbar.server-backup" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$agent"
echo "Installed $agent; run now with: launchctl kickstart gui/$(id -u)/com.sugarbar.server-backup"
