# shellcheck shell=bash
# Apply pending daloRADIUS SQL migrations, oldest first, recording each in
# daloradius_migrations. Upstream ships them as loose files with no record of
# its own; they are written to be re-runnable, but that is not promised, so
# each runs once. A dump is taken first whenever anything is pending.
#
# SQL only. Upstream's own runner also executes *.php migrations; ./package.nix
# fails the build on one nobody has reviewed.
#
# A database without daloRADIUS's tables (a fresh install) is seeded from
# SCHEMA first, which records the release's own migrations as applied.
#
# Environment: SCHEMA, MIGRATIONS_DIR, INDEX_SCRIPT, TABLE_SQL, BACKUP_DIR,
# KEEP.
db=radius

query() { mariadb -N -B "$db" -e "$1"; }

# Every lookup is assigned before it is tested. A failing command substitution
# inside `[ ]` does not trip errexit and reads as empty, which here would mean
# re-seeding over live tables or re-running recorded migrations.
has_tables=$(query "SELECT 1 FROM information_schema.tables WHERE table_schema = '$db' AND table_name = 'operators'")
if [ -z "$has_tables" ]; then
  echo "no daloRADIUS tables; seeding them from $SCHEMA"
  mariadb "$db" <"$SCHEMA"
fi

mariadb "$db" <"$TABLE_SQL"

pending=()
while IFS= read -r path; do
  name=$(basename "$path")
  # Names are interpolated into SQL below.
  [[ $name =~ ^[A-Za-z0-9._-]+\.sql$ ]] || {
    echo "refusing unexpected migration name: $name" >&2
    exit 1
  }
  recorded=$(query "SELECT 1 FROM daloradius_migrations WHERE name = '$name'")
  if [ -z "$recorded" ]; then
    pending+=("$path")
  fi
done < <(
  find "$MIGRATIONS_DIR" -maxdepth 1 -name '*.sql' | LC_ALL=C sort
  # Upstream's index script lives outside migrations/ but is applied the same
  # way, after them.
  echo "$INDEX_SCRIPT"
)

if [ ${#pending[@]} -eq 0 ]; then
  echo "daloRADIUS schema is current; nothing to apply"
  exit 0
fi

stamp=$(date -u +%Y%m%dT%H%M%SZ)
dump="$BACKUP_DIR/radius-$stamp-pre-migrate.sql.gz"
mariadb-dump --single-transaction --routines --triggers "$db" | gzip >"$dump.partial"
mv "$dump.partial" "$dump"
echo "backed up the radius database to $dump"

find "$BACKUP_DIR" -maxdepth 1 -name 'radius-*-pre-migrate.sql.gz' -printf '%f\n' |
  LC_ALL=C sort -r | tail -n +"$((KEEP + 1))" |
  while IFS= read -r old; do rm -f -- "$BACKUP_DIR/$old"; done

for path in "${pending[@]}"; do
  name=$(basename "$path")
  echo "applying $name"
  mariadb "$db" <"$path"
  query "INSERT INTO daloradius_migrations (name, sha256) VALUES ('$name', '$(sha256sum "$path" | cut -d' ' -f1)')"
done
echo "applied ${#pending[@]} migration(s)"
