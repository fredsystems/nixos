<?php
/*
 * fredvps's addition to daloRADIUS (../package.nix installs it): which
 * devices each user has used, and which users each device has been used by.
 *
 * Two sources, merged per (user, device):
 *   radpostauth  every login, Accept or Reject, with its device and access
 *                point (columns fredvps's radius-schema adds). This is the one
 *                that sees a login UniFi never started a session for.
 *   radacct      every accounting session UniFi reported, back to the start.
 *
 * Devices are MAC addresses as UniFi reports them. Phones that randomise
 * their MAC show up as a new device each time they change it.
 *
 * Visible to operators who may see Online Users, which shows the same kind
 * of data: it borrows that page's permission.
 */
    include_once implode(DIRECTORY_SEPARATOR, [ __DIR__, '..', 'common', 'includes', 'config_read.php' ]);
    include implode(DIRECTORY_SEPARATOR, [ $configValues['OPERATORS_LIBRARY'], 'checklogin.php' ]);
    $operator = $_SESSION['operator_user'];

    $operator_perm_file = 'rep_online';
    include implode(DIRECTORY_SEPARATOR, [ $configValues['OPERATORS_LIBRARY'], 'check_operator_perm.php' ]);

    include_once implode(DIRECTORY_SEPARATOR, [ $configValues['OPERATORS_LANG'], 'main.php' ]);
    include implode(DIRECTORY_SEPARATOR, [ $configValues['COMMON_INCLUDES'], 'layout.php' ]);
    require_once implode(DIRECTORY_SEPARATOR, [ $configValues['COMMON_INCLUDES'], 'pdo_connection.php' ]);

    $h = static function ($value) {
        return htmlspecialchars((string)($value ?? ''), ENT_QUOTES, 'UTF-8');
    };
    $param = static function ($key) {
        $value = $_GET[$key] ?? '';
        return is_string($value) ? trim($value) : '';
    };
    $like = static function ($value) {
        return '%' . addcslashes($value, '%_\\') . '%';
    };

    $username = $param('username');
    // Either form a person might paste: AA-BB-CC-... or aa:bb:cc:...
    $mac = strtolower(str_replace('-', ':', $param('mac')));
    $windows = array( '7' => 'last 7 days', '30' => 'last 30 days', '90' => 'last 90 days',
                      '365' => 'last year', '0' => 'all time' );
    $days = array_key_exists($param('days'), $windows) ? $param('days') : '30';
    $limit = 1000;

    $log = "visited page: ";
    $logQuery = "performed query on page: ";

    $title = "Devices";
    $help = "Which devices (MAC addresses) each user has logged in from, from both the login log "
          . "and accounting. 'Other users' counts the other accounts seen on the same device "
          . "in the period. Times are UTC.";
    print_html_prologue($title, $langCode);
    print_title_and_help($title, $help);

    // Search form.
    echo '<form class="row g-2 align-items-end mb-3" method="GET" action="rep-devices.php">';
    printf('<div class="col-auto"><label class="form-label" for="dev-username">Username contains</label>'
         . '<input class="form-control" id="dev-username" name="username" value="%s"></div>', $h($username));
    printf('<div class="col-auto"><label class="form-label" for="dev-mac">MAC contains</label>'
         . '<input class="form-control" id="dev-mac" name="mac" value="%s"></div>', $h($mac));
    echo '<div class="col-auto"><label class="form-label" for="dev-days">Period</label>'
       . '<select class="form-select" id="dev-days" name="days">';
    foreach ($windows as $value => $label) {
        // PHP turns numeric-string keys into ints; $days is a string.
        $value = (string)$value;
        printf('<option value="%s"%s>%s</option>', $h($value), ($value === $days ? ' selected' : ''), $h($label));
    }
    echo '</select></div>';
    echo '<div class="col-auto"><button class="btn btn-primary" type="submit">Search</button></div>';
    echo '</form>';

    $since = ($days === '0') ? '1970-01-02 00:00:00' : gmdate('Y-m-d H:i:s', time() - intval($days) * 86400);

    $postauth = $configValues['CONFIG_DB_TBL_RADPOSTAUTH'];
    $radacct = $configValues['CONFIG_DB_TBL_RADACCT'];
    $userinfo = $configValues['CONFIG_DB_TBL_DALOUSERINFO'];

    $sql = "
        WITH seen AS (
            SELECT username, LOWER(REPLACE(callingstationid, '-', ':')) AS mac,
                   authdate AS t_first, authdate AS t_last,
                   (reply = 'Access-Accept') AS ok, (reply <> 'Access-Accept') AS bad, 0 AS sess,
                   LOWER(REPLACE(LEFT(calledstationid, 17), '-', ':')) AS ap
              FROM `$postauth`
             WHERE callingstationid <> '' AND authdate >= :since1
            UNION ALL
            SELECT username, LOWER(REPLACE(callingstationid, '-', ':')),
                   acctstarttime, COALESCE(acctstoptime, acctupdatetime, acctstarttime),
                   0, 0, 1,
                   LOWER(REPLACE(LEFT(calledstationid, 17), '-', ':'))
              FROM `$radacct`
             WHERE callingstationid <> ''
               AND COALESCE(acctstoptime, acctupdatetime, acctstarttime) >= :since2
        ),
        pairs AS (
            SELECT username, mac, MIN(t_first) AS first_seen, MAX(t_last) AS last_seen,
                   SUM(ok) AS ok, SUM(bad) AS bad, SUM(sess) AS sessions,
                   SUBSTRING_INDEX(MAX(CONCAT(DATE_FORMAT(t_last, '%Y-%m-%d %H:%i:%s'), '|', ap)), '|', -1) AS last_ap
              FROM seen
             GROUP BY username, mac
        ),
        sharing AS (
            SELECT mac, COUNT(*) AS users FROM pairs GROUP BY mac
        )
        SELECT p.username,
               (SELECT TRIM(CONCAT_WS(' ', firstname, lastname)) FROM `$userinfo` u
                 WHERE u.username = p.username LIMIT 1) AS name,
               p.mac, s.users - 1 AS others,
               DATE_FORMAT(p.first_seen, '%Y-%m-%d %H:%i') AS first_seen,
               DATE_FORMAT(p.last_seen, '%Y-%m-%d %H:%i') AS last_seen,
               p.last_ap, p.ok, p.bad, p.sessions
          FROM pairs p
          JOIN sharing s ON s.mac = p.mac
         WHERE (:u = '' OR p.username LIKE :ulike)
           AND (:m = '' OR p.mac LIKE :mlike)
         ORDER BY p.last_seen DESC
         LIMIT $limit";

    $rows = array();
    try {
        $pdo = dalo_pdo_connect($configValues, $_SESSION['location_name'] ?? 'default');
        $statement = $pdo->prepare($sql);
        $statement->execute(array(
            ':since1' => $since, ':since2' => $since,
            ':u' => $username, ':ulike' => $like($username),
            ':m' => $mac, ':mlike' => $like($mac),
        ));
        $rows = $statement->fetchAll(PDO::FETCH_ASSOC);
        $pdo = null;
    } catch (Throwable $exception) {
        error_log('rep-devices query failed: ' . $exception->getMessage());
        $failureMsg = "The device query failed; see the PHP log.";
    }

    if (count($rows) > 0) {
        $self = static function ($key, $value) use ($days) {
            return 'rep-devices.php?' . http_build_query(array( $key => $value, 'days' => $days ));
        };

        printf('<p>%d user/device pair(s)%s.</p>', count($rows),
               (count($rows) >= $limit ? sprintf(', showing the %d most recent; narrow the search to see more', $limit) : ''));

        print_table_top();
        foreach (array('Username', 'Name', 'Device (MAC)', 'Other users', 'First seen', 'Last seen',
                       'Last access point', 'Logins OK', 'Logins failed', 'Sessions') as $col) {
            printf('<th scope="col">%s</th>', $h($col));
        }
        print_table_middle();
        foreach ($rows as $row) {
            $others = intval($row['others']);
            print_table_row(array(
                sprintf('<a href="%s">%s</a>', $h($self('username', $row['username'])), $h($row['username'])),
                $h($row['name']),
                sprintf('<a class="font-monospace" href="%s">%s</a>', $h($self('mac', $row['mac'])), $h($row['mac'])),
                ($others > 0
                    ? sprintf('<a class="badge text-bg-warning" href="%s">%d</a>', $h($self('mac', $row['mac'])), $others)
                    : '0'),
                $h($row['first_seen']),
                $h($row['last_seen']),
                sprintf('<span class="font-monospace">%s</span>', $h($row['last_ap'])),
                $h($row['ok']),
                (intval($row['bad']) > 0 ? sprintf('<span class="text-danger">%s</span>', $h($row['bad'])) : '0'),
                $h($row['sessions']),
            ));
        }
        print_table_bottom();
    } else if (!isset($failureMsg)) {
        $failureMsg = "Nothing to display";
    }

    if (isset($failureMsg)) {
        include_once implode(DIRECTORY_SEPARATOR, [ $configValues['OPERATORS_INCLUDE_MANAGEMENT'], 'actionMessages.php' ]);
    }

    include implode(DIRECTORY_SEPARATOR, [ $configValues['OPERATORS_INCLUDE_CONFIG'], 'logging.php' ]);
    print_footer_and_html_epilogue();
