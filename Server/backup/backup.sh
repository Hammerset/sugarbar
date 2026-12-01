#!/bin/bash
set -euo pipefail
umask 077
export PATH="/opt/homebrew/bin:/usr/local/bin:/Applications/Docker.app/Contents/Resources/bin:/usr/bin:/bin"

DIR="${SUGARBAR_BACKUP_DIR:-$HOME/Documents/privat/sugarbar-backups}"
CONTAINER="${SUGARBAR_DB_CONTAINER:-sugarbar-db-1}"
KEEP="${SUGARBAR_BACKUP_KEEP:-14}"
KEYCHAIN_ITEM="${SUGARBAR_BACKUP_KEYCHAIN_ITEM:-sugarbar-supabase-db}"

mkdir -p "$DIR"
out="$DIR/sugarbar-$(date +%Y-%m-%d-%H%M%S).dump"
if DATABASE_URL="$(security find-generic-password -s "$KEYCHAIN_ITEM" -w 2>/dev/null)"; then
    export DATABASE_URL
    docker run --rm -e DATABASE_URL postgres:17 sh -c 'exec pg_dump -Fc --schema=public "$DATABASE_URL"' > "$out.partial"
else
    docker exec "$CONTAINER" pg_dump -U sugarbar -Fc sugarbar > "$out.partial"
fi
mv "$out.partial" "$out"
echo "$(date '+%F %T') wrote $out ($(wc -c < "$out" | tr -d ' ') bytes)"

ls -1t "$DIR"/sugarbar-*.dump | tail -n +$((KEEP + 1)) | while read -r old; do rm -f "$old"; done
