#!/bin/bash
set -euo pipefail
umask 077
here="$(cd "$(dirname "$0")" && pwd)"
export PATH="${SUGARBAR_PG_BIN:-/opt/homebrew/opt/postgresql@17/bin}:$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
LOG="$HOME/Library/Logs/sugarbar-backup.log"
out=""

finish() {
    local status=$?
    [[ -n $out ]] && rm -f "$out.partial"
    if [[ $status -ne 0 ]]; then
        echo "$(date '+%F %T') backup failed (exit $status)" >&2
        osascript -e "display notification \"See $LOG\" with title \"Sugarbar backup failed\"" || true
    fi
}
trap finish EXIT

DIR="${SUGARBAR_BACKUP_DIR:-$HOME/Documents/privat/sugarbar-backups}"
KEEP="${SUGARBAR_BACKUP_KEEP:-14}"
GCLOUD_CONFIGURATION="${SUGARBAR_GCLOUD_CONFIGURATION:-sugarbar}"
PROJECT="${SUGARBAR_GCP_PROJECT:-sugarbar-hammerset}"
SECRET="${SUGARBAR_DATABASE_SECRET:-sugarbar-database-url}"
if [[ -n ${SUGARBAR_BACKUP_CA:-} ]]; then
    CA="$SUGARBAR_BACKUP_CA"
elif [[ -f $here/supabase-root-2021.crt ]]; then
    CA="$here/supabase-root-2021.crt"
else
    CA="$here/../certs/supabase-root-2021.crt"
fi
[[ -f $CA ]] || { echo "CA file $CA not found" >&2; exit 1; }
REQUIRED_TABLES="accounts tokens records readings doses schema_migrations"

pg_dump --version | grep -q ' 17\.' || { echo "pg_dump 17 not found (brew install postgresql@17)" >&2; exit 1; }

url="$(gcloud --configuration "$GCLOUD_CONFIGURATION" secrets versions access latest --secret "$SECRET" --project "$PROJECT")"

# The secret's sslrootcert is a path in the server image; PG* env vars keep the password off argv and disk.
connect='
import os, sys, urllib.parse as p
try:
    u = p.urlsplit(os.environ.pop("SUGARBAR_DATABASE_URL"))
    env = dict(os.environ, PGHOST=u.hostname, PGPORT=str(u.port or 5432), PGUSER=p.unquote(u.username or ""),
               PGPASSWORD=p.unquote(u.password or ""), PGDATABASE=p.unquote(u.path.lstrip("/")),
               PGSSLMODE="verify-full", PGSSLROOTCERT=sys.argv[1])
except Exception:
    sys.exit("could not parse the database URL from Secret Manager")
os.execvpe("pg_dump", ["pg_dump"] + sys.argv[2:], env)
'

mkdir -p "$DIR"
out="$DIR/sugarbar-$(date +%Y-%m-%d-%H%M%S).dump"
SUGARBAR_DATABASE_URL="$url" /usr/bin/python3 -I -c "$connect" "$CA" -Fc --schema=public --no-password -f "$out.partial"
unset url
toc="$(pg_restore --list "$out.partial")"
for table in $REQUIRED_TABLES; do
    grep -q "TABLE DATA public $table " <<< "$toc" || { echo "dump has no data entry for $table" >&2; exit 1; }
done
# An empty or wrong database still gives a valid archive; real dumps always hold readings and records.
for table in readings records; do
    rows="$(pg_restore --data-only --table "$table" -f - "$out.partial" | awk '/^COPY /{on=1; next} /^\\\.$/{on=0} on{n++} END{print n+0}')"
    [[ $rows -gt 0 ]] || { echo "dump has no rows in $table" >&2; exit 1; }
done
mv "$out.partial" "$out"
echo "$(date '+%F %T') wrote $out ($(wc -c < "$out" | tr -d ' ') bytes)"

ls -1t "$DIR"/sugarbar-[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9].dump \
    | tail -n +$((KEEP + 1)) | while read -r old; do rm -f "$old"; done
