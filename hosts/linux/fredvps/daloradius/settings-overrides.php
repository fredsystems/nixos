// fredvps's values for daloRADIUS settings, applied over the pinned
// release's app/common/includes/daloradius.conf.php.sample to make the seed
// for /var/lib/daloradius/daloradius.conf.php (see ./default.nix). Only
// values that differ from upstream's belong here: everything else follows the
// release, so a new release's keys reach the live file on its deploy.
//
// One `$configValues['KEY'] = value;` per line. The build fails if a key here
// is missing from the sample, which means upstream renamed or dropped it.

// MariaDB over its socket as the daloradius system user: no password.
$configValues['CONFIG_DB_USER'] = 'daloradius';
$configValues['CONFIG_DB_PASS'] = '';
$configValues['CONFIG_DB_NAME'] = 'radius';

// State under /var/lib/daloradius. The templates path is a symlink to the
// current package's, kept stable across upgrades (tmpfiles in ./default.nix).
$configValues['CONFIG_PATH_DALO_VARIABLE_DATA'] = '/var/lib/daloradius/var';
$configValues['CONFIG_PATH_DALO_TEMPLATES_DIR'] = '/var/lib/daloradius/templates';
$configValues['CONFIG_LOG_FILE'] = '/var/lib/daloradius/var/log/daloradius.log';
// The log pages read files that ./logs.nix copies out of the journal. The
// System log is only the RADIUS stack's units, and there is no boot log for
// it to show: an empty path leaves that page saying it found none.
$configValues['CONFIG_RADIUSLOG_FILE'] = '/var/log/radius/radius.log';
$configValues['CONFIG_SYSLOG_FILE'] = '/var/log/radius/services.log';
$configValues['CONFIG_BOOTLOG_FILE'] = '';

// The test-user page's RADIUS secret lives in the nas table, not in this repo;
// set it from the UI (Config > Maintenance).
$configValues['CONFIG_MAINT_TEST_USER_RADIUSSECRET'] = '';
