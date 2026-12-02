#!/usr/bin/env bash
# Copy atticd's database from SQLite into PostgreSQL, keeping every row,
# including the cache's NAR signing keypair. Plan 10
# (agent-docs/plans/PLAN_10_ATTIC_POSTGRES.md); run as root on the attic host.
#
#   attic-sqlite-to-postgres.sh SQLITE_DB PG_DATABASE
#
# SQLITE_DB is only read, through SQLite's backup API, so it is safe while
# atticd is running (the copy is then only as fresh as the snapshot; for the
# real cut-over atticd is stopped first). PG_DATABASE must exist; the script
# refuses to load into attic tables that already hold rows.
#
# The schema is created by atticd's own migrations (`--mode db-migrations`),
# run with the deployed atticd binary, and handed to the `atticd` role. Rows
# are exported per table as CSV, in which SQLite leaves NULL unquoted and
# quotes an empty string, the distinction PostgreSQL's CSV COPY reads back,
# and loaded parents-first in one transaction, so PostgreSQL checks every
# value against atticd's column types and foreign keys. The id sequences
# are then moved past the copied rows and the tables analysed.
#
# Needs sqlite3 on PATH (e.g. `nix shell nixpkgs#sqlite`); atticd, its
# config and its environment file are read from the atticd unit, psql from
# the postgresql unit.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 SQLITE_DB PG_DATABASE" >&2
  exit 2
fi
sqlite_db=$1
pg_db=$2

[[ $EUID -eq 0 ]] || {
  echo "run as root" >&2
  exit 1
}
[[ -r "$sqlite_db" ]] || {
  echo "cannot read $sqlite_db" >&2
  exit 1
}
command -v sqlite3 >/dev/null || {
  echo "sqlite3 is not on PATH" >&2
  exit 1
}

# Parents before children: object needs cache and nar, chunkref needs nar
# and chunk.
tables=(cache nar chunk object chunkref)

exec_start=$(systemctl show -p ExecStart --value atticd.service)
atticd=$(grep -oE 'path=[^ ;]+' <<<"$exec_start" | head -1 | cut -d= -f2)
config=$(grep -oE '\-f [^ ;]+' <<<"$exec_start" | head -1 | cut -d' ' -f2)
env_file=$(systemctl show -p EnvironmentFiles --value atticd.service | cut -d' ' -f1)
pg_bin=$(dirname "$(systemctl show -p ExecStart --value postgresql.service |
  grep -oE 'path=[^ ;]+' | head -1 | cut -d= -f2)")
for f in "$atticd" "$config" "$env_file" "$pg_bin/psql"; do
  [[ -e "$f" ]] || {
    echo "not found: $f" >&2
    exit 1
  }
done

work=$(mktemp -d /var/tmp/attic-copy.XXXXXX)
chmod 0755 "$work"
trap 'rm -rf "$work"' EXIT

step_start=
step() {
  [[ -z "$step_start" ]] || echo "  ($((SECONDS - step_start)) s)"
  step_start=$SECONDS
  echo "==> $*"
}

psql_pg() {
  runuser -u postgres -- "$pg_bin/psql" -X -q -v ON_ERROR_STOP=1 -d "$pg_db" "$@"
}

step "checking that $pg_db holds no attic rows"
for t in "${tables[@]}"; do
  exists=$(psql_pg -tA -c "SELECT to_regclass('public.$t') IS NOT NULL")
  [[ "$exists" == t ]] || continue
  n=$(psql_pg -tA -c "SELECT count(*) FROM public.$t")
  if [[ "$n" != 0 ]]; then
    echo "$pg_db.$t already has $n rows; refusing to load" >&2
    exit 1
  fi
done

step "snapshotting $sqlite_db"
sqlite3 "file:$sqlite_db?mode=ro" ".backup '$work/snapshot.db'"

step "creating the schema with atticd's migrations"
sed -E "s|^url = \"sqlite:[^\"]*\"|url = \"postgresql:///$pg_db?host=/run/postgresql\&user=postgres\"|" \
  "$config" >"$work/atticd.toml"
grep -q "^url = \"postgresql:///$pg_db?" "$work/atticd.toml" || {
  echo "could not point the config's database.url at $pg_db" >&2
  exit 1
}
chmod 0644 "$work/atticd.toml"
(
  set -a
  # shellcheck source=/dev/null
  . "$env_file"
  set +a
  runuser -u postgres --preserve-environment -- \
    "$atticd" -f "$work/atticd.toml" --mode db-migrations
)
psql_pg <<'EOF'
DO $$
DECLARE t record;
BEGIN
  FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
    EXECUTE format('ALTER TABLE public.%I OWNER TO atticd', t.tablename);
  END LOOP;
END $$;
EOF

step "exporting from SQLite"
for t in "${tables[@]}"; do
  cols=$(psql_pg -tA -c "SELECT string_agg(quote_ident(column_name), ',' ORDER BY ordinal_position)
                         FROM information_schema.columns
                         WHERE table_schema = 'public' AND table_name = '$t'")
  [[ -n "$cols" ]] || {
    echo "the migrations created no table $t" >&2
    exit 1
  }
  echo "$cols" >"$work/$t.columns"
  sqlite3 -csv "$work/snapshot.db" "SELECT $cols FROM \"$t\" ORDER BY id" >"$work/$t.csv"
  echo "    $t: $(wc -l <"$work/$t.csv") lines"
done
chmod 0644 "$work"/*.csv

step "loading into $pg_db"
{
  echo "BEGIN;"
  for t in "${tables[@]}"; do
    echo "\\copy public.$t ($(cat "$work/$t.columns")) FROM '$work/$t.csv' WITH (FORMAT csv)"
  done
  for t in "${tables[@]}"; do
    echo "SELECT setval(pg_get_serial_sequence('public.$t', 'id'),
                        COALESCE(max(id), 1), max(id) IS NOT NULL) FROM public.$t;"
  done
  echo "COMMIT;"
} | psql_pg >/dev/null

step "analysing"
psql_pg -c "ANALYZE"

step "verifying"
fail=0
for t in "${tables[@]}"; do
  a=$(sqlite3 "$work/snapshot.db" "SELECT count(*) FROM \"$t\"")
  b=$(psql_pg -tA -c "SELECT count(*) FROM public.$t")
  printf '    %-9s sqlite %9s  postgres %9s  %s\n' "$t" "$a" "$b" "$([[ "$a" == "$b" ]] && echo ok || echo MISMATCH)"
  [[ "$a" == "$b" ]] || fail=1
done
ka=$(sqlite3 "$work/snapshot.db" "SELECT name || ':' || keypair FROM cache ORDER BY id" | sha256sum)
kb=$(psql_pg -tA -c "SELECT name || ':' || keypair FROM cache ORDER BY id" | sha256sum)
if [[ "$ka" == "$kb" ]]; then
  echo "    cache keypairs: identical"
else
  echo "    cache keypairs: DIFFER"
  fail=1
fi
echo "  ($((SECONDS - step_start)) s)"
if ((fail)); then
  echo "verification FAILED" >&2
  exit 1
fi
echo "done in ${SECONDS} s"
