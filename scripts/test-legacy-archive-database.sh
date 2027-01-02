#!/usr/bin/env bash
# VAY-1363: dumps and restores three small databases with scripts/legacy-archive-database.sh, on a throwaway
# local server. PG_BIN is a PostgreSQL bin folder; by default the newest one in the usual places.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
PG_BIN="${PG_BIN:-$({ ls -d /usr/lib/postgresql/*/bin /opt/homebrew/opt/postgresql@*/bin 2>/dev/null || true; } | sort -V | tail -1)}"
[[ -x "$PG_BIN/initdb" ]] || { echo "No PostgreSQL server found; set PG_BIN." >&2; exit 2; }
export PATH="$PG_BIN:$PATH"
root="$(mktemp -d)"
port="${PGPORT_TEST:-26217}"
trap 'pg_ctl -D "$root/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$root"' EXIT
initdb -D "$root/data" -U owner --auth=trust --encoding=UTF8 >/dev/null
pg_ctl -D "$root/data" -w -l "$root/server.log" -o "-p $port -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" start >/dev/null
base="postgresql://owner@127.0.0.1:$port"
for database in vayada_pms_db vayada_booking_db vayada_auth_db; do
  psql "$base/postgres" -XqAtc "CREATE DATABASE $database"
  psql "$base/$database" -XqAt -v ON_ERROR_STOP=1 <<'SQL'
CREATE TABLE hotels (id int PRIMARY KEY, name text); INSERT INTO hotels SELECT n, 'hotel ' || n FROM generate_series(1, 25) n;
CREATE SCHEMA other; CREATE TABLE other."Odd name" (x int); INSERT INTO other."Odd name" VALUES (1);
SQL
done
psql "$base/vayada_pms_db" -XqAt -c "CREATE TABLE affiliate_clicks (ip_address text); INSERT INTO affiliate_clicks VALUES ('203.0.113.7')"
export PMS_URL="$base/vayada_pms_db" BOOKING_URL="$base/vayada_booking_db" AUTH_URL="$base/vayada_auth_db" WORK="$root/work"
run() { bash scripts/legacy-archive-database.sh "$1"; }

run dump | tee "$root/dump.log"
grep -q '^ARCHIVE_COMPLETE dump sha256=' "$root/dump.log"
run restore | tee "$root/restore.log"
grep -q '^RESTORED vayada_pms_db tables=3 rows=26$' "$root/restore.log"
grep -q '^ARCHIVE_COMPLETE restore$' "$root/restore.log"
# The visitor's IP address is not in the archive.
pg_restore -f - "$WORK/vayada_pms_db.dump" > "$root/pms.sql"
grep -q 'CREATE TABLE public.affiliate_clicks' "$root/pms.sql"
if grep -q '203.0.113.7' "$root/pms.sql"; then echo "A visitor IP is in the archive" >&2; exit 1; fi

# A restore that lost a row is refused.
mkdir "$root/changed" && tar -xf "$WORK/archive.tar" -C "$root/changed"
(cd "$root/changed" && sed 's/^public.hotels\t25$/public.hotels\t26/' vayada_auth_db.counts > c && mv c vayada_auth_db.counts &&
  sha256sum -- *.dump *.counts > SHA256SUMS && tar -cf "$WORK/archive.tar" -- *)
if run restore > "$root/changed.log" 2>&1; then echo "A wrong row count was accepted" >&2; exit 1; fi
grep -q 'ARCHIVE_FAILED: vayada_auth_db differs' "$root/changed.log"
# So is a damaged dump.
(cd "$root/changed" && printf x >> vayada_pms_db.dump && tar -cf "$WORK/archive.tar" -- *)
if run restore > "$root/damaged.log" 2>&1; then echo "A damaged dump was accepted" >&2; exit 1; fi
# And an affiliate_clicks table that moved, so its rows would slip in.
psql "$base/vayada_pms_db" -XqAt -c "ALTER TABLE affiliate_clicks SET SCHEMA other"
if run dump > "$root/moved.log" 2>&1; then echo "Visitor IPs could be archived" >&2; exit 1; fi
grep -q 'is not where it was' "$root/moved.log"
echo "legacy-archive-database: OK"
