#!/usr/bin/env bash
# VAY-1363: the PostgreSQL half of scripts/legacy-archive.sh, inside a one-off ECS task (postgres image).
#   dump     reads each old database in one read-only snapshot: pg_dump plus exact row counts per table
#   restore  restores each downloaded dump into an empty throwaway server here and compares the counts
# It never writes to a production database. Only table names and row counts are printed.
set -euo pipefail
umask 022
work="${WORK:-/work}"
databases="${DATABASES:-vayada_pms_db vayada_booking_db vayada_auth_db}"
# VAY-2236: visitors' IP addresses are left out. The table itself stays in the archive, empty.
without_rows=public.affiliate_clicks

# Row counts of every ordinary table, one "schema.table<TAB>rows" per line, sorted.
count_sql="SELECT format('SELECT %L || chr(9) || count(*) FROM %I.%I;', n.nspname || '.' || c.relname, n.nspname, c.relname)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'r' AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg_toast%'
ORDER BY 1"

url_for() {
  case "$1" in
    vayada_pms_db) printf '%s' "$PMS_URL" ;;
    vayada_booking_db) printf '%s' "$BOOKING_URL" ;;
    vayada_auth_db) printf '%s' "$AUTH_URL" ;;
    *) echo "ARCHIVE_FAILED: unknown database" >&2; return 1 ;;
  esac
}

dump() {
  local database url snapshot line out in
  mkdir -p "$work"
  if [[ -n "${RDS_CA:-}" ]]; then
    printf '%s' "$RDS_CA" > /tmp/rds-ca.pem
    export PGSSLMODE=verify-full PGSSLROOTCERT=/tmp/rds-ca.pem
  fi
  export PGOPTIONS='-c default_transaction_read_only=on'
  for database in $databases; do
    url="$(url_for "$database")"
    [[ "$url" == */"$database" ]] || { echo "ARCHIVE_FAILED: $database URL is not pinned" >&2; return 1; }
    # One open snapshot serves both pg_dump and the counts, so live writes can't make them differ.
    coproc SESSION { psql "$url" -XqAt -v ON_ERROR_STOP=1; }
    in="${SESSION[1]}" out="${SESSION[0]}"
    echo "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY; SELECT 'snapshot ' || pg_export_snapshot();" >&"$in"
    read -r -t 60 line <&"$out"
    snapshot="${line#snapshot }"
    [[ "$line" == "snapshot "* && "$snapshot" =~ ^[0-9A-F-]+$ ]] || { echo "ARCHIVE_FAILED: no snapshot for $database" >&2; return 1; }
    pg_dump "$url" --snapshot="$snapshot" --format=custom --no-owner --no-acl \
      --exclude-table-data="$without_rows" --file="$work/$database.dump"
    printf '%s \\gexec\n%s\n' "$count_sql" "SELECT 'end';" >&"$in"
    : > "$work/$database.counts"
    while read -r -t 300 line <&"$out" && [[ "$line" != end ]]; do
      [[ "$line" == "$without_rows"$'\t'* ]] && line="$without_rows"$'\t0'
      printf '%s\n' "$line" >> "$work/$database.counts"
    done
    [[ "$line" == end ]] || { echo "ARCHIVE_FAILED: counts of $database stopped" >&2; return 1; }
    echo 'ROLLBACK; \q' >&"$in"
    wait "$SESSION_PID"
    [[ -s "$work/$database.counts" ]] || { echo "ARCHIVE_FAILED: $database has no tables" >&2; return 1; }
    [[ "$database" != vayada_pms_db ]] || grep -q "^$without_rows"$'\t0$' "$work/$database.counts" || {
      echo "ARCHIVE_FAILED: $without_rows is not where it was, so its rows would be archived" >&2; return 1;
    }
    echo "DUMPED $database tables=$(wc -l < "$work/$database.counts" | tr -d ' ') bytes=$(wc -c < "$work/$database.dump" | tr -d ' ')"
  done
  cd "$work"
  sha256sum -- *.dump *.counts > SHA256SUMS
  tar -cf archive.tar -- *.dump *.counts SHA256SUMS
  echo "ARCHIVE_COMPLETE dump sha256=$(sha256sum < archive.tar | cut -d' ' -f1)"
}

restore() {
  local database files socket
  echo "DOWNLOADED sha256=$(sha256sum < "$work/archive.tar" | cut -d' ' -f1)"
  # data stays global: the EXIT trap still needs it.
  files="$(mktemp -d)" data="$(mktemp -d)" socket="$(mktemp -d)"
  tar -xf "$work/archive.tar" -C "$files"
  (cd "$files" && sha256sum --check SHA256SUMS)
  initdb -D "$data" -U archive --auth=trust --encoding=UTF8 >/dev/null
  # No TCP: only this container can reach the throwaway server.
  pg_ctl -D "$data" -w -l "$data/server.log" -o "-c listen_addresses='' -k $socket -c fsync=off" start >/dev/null
  trap 'pg_ctl -D "$data" -m immediate stop >/dev/null 2>&1 || true' EXIT
  export PGHOST="$socket" PGUSER=archive
  for database in $databases; do
    createdb "$database"
    pg_restore --exit-on-error --no-owner --no-acl --dbname="$database" "$files/$database.dump"
    psql -d "$database" -XqAt -v ON_ERROR_STOP=1 <<<"$count_sql \\gexec" > "$data/restored.counts"
    diff "$files/$database.counts" "$data/restored.counts" || { echo "ARCHIVE_FAILED: $database differs" >&2; return 1; }
    awk -F '\t' -v d="$database" '{rows += $2} END {print "RESTORED " d " tables=" NR " rows=" rows}' "$data/restored.counts"
  done
  echo "ARCHIVE_COMPLETE restore"
}

case "${1:-}" in
  dump | restore) "$1" ;;
  *) echo "Usage: legacy-archive-database.sh dump|restore" >&2; exit 2 ;;
esac
