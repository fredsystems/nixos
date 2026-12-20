# shellcheck shell=bash
# Seed daloRADIUS's settings file, or add the keys a newer release introduced.
#
# The file is state: the operator UI rewrites it from its config pages, so
# existing values are never touched. Keys present in the seed but missing
# from the live file are appended with the seed's values; without them, pages
# that read a new key hit an undefined index.
#
# Environment: SEED, LIVE, TEMPLATES.
if [ ! -e "$LIVE" ]; then
  install -m 0640 "$SEED" "$LIVE"
  echo "seeded $LIVE"
  exit 0
fi

# The one value this rewrites: earlier seeds pointed the templates directory
# into the store, at a package an upgrade replaces and garbage collection
# eventually deletes. TEMPLATES is a stable path to the current package's.
key="CONFIG_PATH_DALO_TEMPLATES_DIR"
if grep -qE "^\\\$configValues\['$key'\] = '/nix/store/" "$LIVE"; then
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  cp -p "$LIVE" "$LIVE.$stamp.$key.bak"
  sed -E "s|^(\\\$configValues\['$key'\] = )'/nix/store/[^']*';|\1'$TEMPLATES';|" "$LIVE" >"$LIVE.next"
  chmod 0640 "$LIVE.next"
  php -l "$LIVE.next" >/dev/null
  mv "$LIVE.next" "$LIVE"
  echo "pointed $key at $TEMPLATES (previous copy: $LIVE.$stamp.$key.bak)"
fi

# Settings whose stock value is wrong on this host and that an earlier seed
# left at it. Each is replaced by the seed's line, but only while the live
# file still has the stock line exactly, so a value set from the UI is kept.
replace_stock() {
  local key=$1 stock=$2 stock_line seed_line
  stock_line="\$configValues['$key'] = '$stock';"
  grep -qxF "$stock_line" "$LIVE" || return 0
  seed_line=$(grep -m1 -E "^\\\$configValues\['$key'\] = " "$SEED")
  [ -n "$seed_line" ] && [ "$seed_line" != "$stock_line" ] || return 0
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  cp -p "$LIVE" "$LIVE.$stamp.$key.bak"
  KEY_LINE="$stock_line" NEW_LINE="$seed_line" gawk '
    $0 == ENVIRON["KEY_LINE"] { print ENVIRON["NEW_LINE"]; next } { print }
  ' "$LIVE" >"$LIVE.next"
  chmod 0640 "$LIVE.next"
  php -l "$LIVE.next" >/dev/null
  mv "$LIVE.next" "$LIVE"
  echo "replaced the stock $key with the seed's (previous copy: $LIVE.$stamp.$key.bak)"
}

# No syslog file on NixOS, nor a boot log daloRADIUS may read; ./logs.nix.
replace_stock CONFIG_SYSLOG_FILE /var/log/syslog
replace_stock CONFIG_BOOTLOG_FILE /var/log/boot.log

# Single-line `$configValues['KEY'] = ...;` entries only; that is how both the
# seed and upstream's sample write every scalar setting.
missing=$(
  gawk '
    match($0, /^[[:space:]]*\$configValues\[\x27([A-Z0-9_]+)\x27\][[:space:]]*=/, m) {
      if (FNR == NR) { have[m[1]] = 1 }
      else if (!(m[1] in have) && /;[[:space:]]*$/) { print }
    }
  ' "$LIVE" "$SEED"
)

if [ -z "$missing" ]; then
  echo "$LIVE has every key; nothing to add"
  exit 0
fi

stamp=$(date -u +%Y%m%dT%H%M%SZ)
cp -p "$LIVE" "$LIVE.$stamp.bak"

next="$LIVE.next"
# Drop a closing tag, if any, so the additions stay inside PHP.
grep -v '^[[:space:]]*?>[[:space:]]*$' "$LIVE" >"$next"
{
  echo
  echo "// Added $stamp from the seed for keys introduced by a daloRADIUS upgrade."
  echo "$missing"
} >>"$next"
chmod 0640 "$next"

php -l "$next" >/dev/null
mv "$next" "$LIVE"
echo "added $(echo "$missing" | wc -l) key(s) to $LIVE (previous copy: $LIVE.$stamp.bak):"
echo "$missing" | sed -E 's/=.*/= .../'
