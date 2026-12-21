{
  config,
  lib,
  pkgs,
  ...
}:
# FreeRADIUS for the NATCA office's UniFi networks, migrated from the
# zabnatca.org VPS (86.38.218.239), with MariaDB holding users, NAS clients,
# accounting and the post-auth log. daloRADIUS (../daloradius) manages it.
# Two kinds of client, with the same accounts: the hotspot portal, which
# sends plain MS-CHAPv2, and WPA-Enterprise (802.1X) networks.
#
# The config is the package's stock raddb plus ./raddb.patch, which carries
# the same changes the old host made to its stock config (SQL on MySQL, NAS
# clients read from the database) and these of its own:
#
#   - EAP for 802.1X: PEAP-MSCHAPv2 and TTLS only, on the Let's Encrypt
#     certificate nginx already gets for ${host} (below). Devices check
#     it by that name. The old host ran EAP on FreeRADIUS's expired example
#     certificate.
#   - A PEAP or TTLS login is logged, and sent to the AP for its accounting,
#     under the name the inner tunnel authenticated, not the outer identity,
#     which a device may set to "anonymous".
#   - auth_log on, so every login request is kept as received: for EAP only
#     the first of its dozen round trips, without the EAP payload. MS-CHAP
#     challenge/response is stripped from it; it is crackable offline.
#   - The post-auth table records each login's device (Calling-Station-Id)
#     and access point (Called-Station-Id), in two columns radius-schema adds
#     to the stock table, and never its password: a PAP login used to store
#     it in plain text. daloRADIUS's Devices page reads them.
#   - auth = yes in radiusd.conf: a "Login OK" / "Login incorrect" line per
#     request, with the device, for daloRADIUS's RADIUS log page
#     (../daloradius/logs.nix).
#   - An interim update newer than a session's stop reopens it (below).
#   - No password to the database: FreeRADIUS connects over the local socket
#     as the radius system user.
#
# Client shared secrets live in the nas table, as on the old host, so this
# module holds no secrets at all.
#
# FreeRADIUS reads the nas table once, at startup. A NAS added or edited in
# daloRADIUS is ignored, its requests dropped as from an unknown client, until
# `systemctl restart freeradius`. daloRADIUS has no reload hook: it names a
# nasreload table but never writes to it, and FreeRADIUS does not watch it.
let
  # The office's public address, where the UniFi controller's RADIUS traffic
  # comes from. Also in the nas table, which is what FreeRADIUS actually
  # authenticates against; this copy only gates the firewall.
  officeIP = "209.181.112.106";

  # Who may send UDP 1812/1813 at all: the office, plus home and the tailnet
  # for testing and for a future tunnelled NAS. FreeRADIUS still ignores
  # anyone without a nas row. Everything else is logged for radius-probe.
  allowedSources = [
    officeIP
    config.shared.homePublicIPv4
    "100.64.0.0/10"
  ];

  package = pkgs.freeradius.override { withMysql = true; };

  # EAP's server certificate: the one nginx gets for daloRADIUS
  # (../daloradius), shared through a group of its own rather than nginx's,
  # which can read every site's key.
  host = "radius.zabnatca.org";
  certDir = config.security.acme.certs.${host}.directory;
  certGroup = "radius-tls";

  mariadb = "${config.services.mysql.package}/bin/mariadb";

  # Columns this host adds to FreeRADIUS's stock schema. Appended, so nothing
  # that reads the table by position moves. ADD COLUMN is instant here and
  # keeps every row's authdate (an UPDATE would not: the column is ON UPDATE
  # CURRENT_TIMESTAMP).
  #
  # calledstationid is "AP-MAC:SSID". An SSID is up to 32 octets, and
  # FreeRADIUS escapes any unsafe one into three, so 253 (the longest any
  # RADIUS attribute can be) rather than radacct's 50: the post-auth insert
  # truncates to these widths anyway: in strict mode an over-long value fails
  # the insert, and the login, still accepted, goes unrecorded (the VM test
  # saw exactly that at 50). MODIFY widens a column a first
  # version of this created at 50; on a current one it changes nothing.
  schemaSql = pkgs.writeText "radius-schema.sql" ''
    ALTER TABLE radpostauth
      ADD COLUMN IF NOT EXISTS callingstationid varchar(50) NOT NULL DEFAULT "",
      ADD COLUMN IF NOT EXISTS calledstationid varchar(253) NOT NULL DEFAULT "";
    ALTER TABLE radpostauth
      MODIFY COLUMN calledstationid varchar(253) NOT NULL DEFAULT "";
    CREATE INDEX IF NOT EXISTS idx_radpostauth_callingstationid
      ON radpostauth (callingstationid);
  '';

  # UniFi sends an interim update every 5 minutes (the "NATCA VPS" RADIUS
  # profile) while the device is connected. Three missed is gone.
  staleAfterMinutes = 15;

  # UniFi keeps one accounting session per guest authorization (7 days). It
  # sends a Stop when the device disconnects, then resumes updating the same
  # session when the device returns, and it sends nothing when the
  # authorization expires, nor ever for a login whose authorization never
  # took effect. daloRADIUS counts a session without a stop time as online,
  # so returning devices showed offline and dead sessions stayed online for
  # months. The interim-update query in ./raddb.patch reopens a stopped
  # session on any newer update; this closes one at its last update once it
  # goes quiet.
  closeStaleSql = pkgs.writeText "radius-close-stale.sql" ''
    UPDATE radacct
      SET acctstoptime = acctupdatetime, acctterminatecause = "Stale-Session"
      WHERE acctstoptime IS NULL
        AND acctupdatetime < UTC_TIMESTAMP() - INTERVAL ${toString staleAfterMinutes} MINUTE;
    SELECT ROW_COUNT();
  '';

  raddb =
    pkgs.runCommand "raddb-natca"
      {
        nativeBuildInputs = [ pkgs.patch ];
      }
      ''
        cp -r ${package}/etc/raddb $out
        chmod -R u+w $out
        cd $out
        patch -p1 --forward --no-backup-if-mismatch < ${./raddb.patch}

        substituteInPlace mods-available/eap --replace-fail @certDir@ ${certDir}
        ln -s ../mods-available/sql mods-enabled/sql

        # Stock clients.conf defines localhost with the secret "testing123".
        # Every client comes from the nas table instead.
        cp ${./clients.conf} clients.conf
      '';
in
{
  services = {
    freeradius = {
      enable = true;
      inherit package;
      configDir = raddb;
    };

    mysql = {
      enable = true;
      package = pkgs.mariadb;

      # A fresh install gets FreeRADIUS's empty schema so it starts.
      # daloRADIUS seeds its own tables (daloradius-migrate): this value is part
      # of mysql.service, so anything here that changed with a daloRADIUS
      # release would restart MariaDB, and FreeRADIUS with it, on every bump.
      initialDatabases = [
        {
          name = "radius";
          schema = "${package}/etc/raddb/mods-config/sql/main/mysql/schema.sql";
        }
      ];

      ensureUsers = [
        {
          name = "radius";
          ensurePermissions."radius.*" = "ALL PRIVILEGES";
        }
      ];

      settings.mysqld = {
        # Every client is local.
        skip-networking = true;
        default-time-zone = "+00:00";

        # Matches the old host. MariaDB 11's default collation differs, and
        # FreeRADIUS compares usernames in SQL.
        character-set-server = "utf8mb4";
        collation-server = "utf8mb4_general_ci";

        # The old host's, verbatim. daloRADIUS's schema relies on zero-date
        # defaults, which NO_ZERO_DATE (absent here) would reject.
        sql_mode = "STRICT_TRANS_TABLES,ERROR_FOR_DIVISION_BY_ZERO,NO_AUTO_CREATE_USER,NO_ENGINE_SUBSTITUTION";

        # The database is about 10 MB.
        innodb_buffer_pool_size = "64M";
      };
    };

    # Fed by the radius-probe LOG rule in networking.firewall below.
    fail2ban.jails.radius-probe.settings = {
      enabled = true;
      filter = "radius-probe";
      # Jails default to tcp, and the ban action keeps that in its DROP rule,
      # so a banned prober's UDP would still reach the LOG rule.
      protocol = "all";
      # One packet is enough, as with port-decoy: nothing legitimate is outside
      # allowedSources.
      maxretry = 1;
      findtime = "1d";
    };
  };

  systemd = {
    services = {
      freeradius = {
        # NAS clients are loaded from the database at startup, and EAP will
        # not start without its certificate. acme-${host} puts a self-signed
        # one in place until Let's Encrypt has issued the real one.
        requires = [ "mysql.service" ];
        wants = [ "acme-${host}.service" ];
        after = [
          "mysql.service"
          "acme-${host}.service"
        ];

        # The old host ran in UTC and its 11 months of records are UTC. %S in the
        # SQL queries is formatted in this process's local time, and this host is
        # not on UTC.
        environment.TZ = "UTC";

        serviceConfig.RuntimeDirectory = "radiusd";
      };

      # Before FreeRADIUS, whose post-auth insert names the new columns: without
      # them every insert fails and logins, still accepted, go unrecorded.
      radius-schema = {
        description = "Add fredvps's columns to the RADIUS schema";
        requires = [ "mysql.service" ];
        after = [ "mysql.service" ];
        before = [ "freeradius.service" ];
        requiredBy = [ "freeradius.service" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "radius";
          Group = "radius";
          StandardInput = "file:${schemaSql}";
          ExecStart = "${mariadb} radius";
        };
      };

      radius-close-stale = {
        description = "Close RADIUS sessions UniFi has stopped updating";
        requires = [ "mysql.service" ];
        after = [ "mysql.service" ];
        serviceConfig = {
          Type = "oneshot";
          User = "radius";
          Group = "radius";
        };
        # Silent unless it closed something.
        script = ''
          closed=$(${mariadb} -N radius < ${closeStaleSql})
          if [ "$closed" != 0 ]; then
            echo "closed $closed session(s) without an update for ${toString staleAfterMinutes} minutes"
          fi
        '';
      };
    };

    timers.radius-close-stale = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "5min";
        OnUnitActiveSec = "5min";
      };
    };

    # The detail and auth_log files: every packet, one file per day. The old
    # host never cleaned them up (1.5 GB in 11 months).
    tmpfiles.settings."10-radius-detail"."/var/log/radius/radacct".e.age = "90d";
  };

  security.acme.certs.${host} = {
    group = certGroup;
    # FreeRADIUS reads the certificate at startup. A restart (a second's
    # outage, every couple of months) is certain to pick up the new one.
    postRun = "systemctl --no-block try-restart freeradius.service";
  };
  users.groups.${certGroup}.members = [
    "radius"
    config.services.nginx.user
  ];

  # Appended ahead of nixos-fw's final refuse, like the decoy LOG rules in
  # ../configuration.nix. The accepts come first, so the LOG rule sees only
  # senders that are not allowed; it logs, and the packet is still refused.
  #
  # The LOG rule feeds the radius-probe jail below, exactly as the decoy rules
  # feed port-decoy, including its exposure: a forged source address can get
  # an innocent address banned. That is the same as a forged SYN to a decoy
  # port, and unlike the UDP amplification probes ../configuration.nix keeps
  # out of the decoys, nobody sends RADIUS with a victim's address by accident:
  # FreeRADIUS never answers an unknown sender.
  #
  # If the office's ISP ever renumbers it, its RADIUS traffic lands here and
  # the office is banned host-wide. RADIUS would be down already; update
  # officeIP (and the nas row) and unban it.
  networking.firewall.extraCommands =
    lib.concatMapStrings (src: ''
      iptables -w -A nixos-fw -p udp -s ${src} -m multiport --dports 1812,1813 -j nixos-fw-accept
    '') allowedSources
    + ''
      ip46tables -w -A nixos-fw -p udp -m multiport --dports 1812,1813 \
        -m limit --limit 30/m --limit-burst 30 \
        -j LOG --log-level info --log-prefix "radius-probe: "
    '';

  environment.etc."fail2ban/filter.d/radius-probe.conf".text = ''
    [Definition]
    failregex = ^.*\bradius-probe:\s.*\bSRC=<HOST>\b.*\bDPT=181[23]\b
    ignoreregex =
    journalmatch = _TRANSPORT=kernel
  '';

}
