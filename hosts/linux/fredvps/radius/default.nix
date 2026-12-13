{
  config,
  lib,
  pkgs,
  ...
}:
# FreeRADIUS for the NATCA office's UniFi hotspot portal, migrated from the
# zabnatca.org VPS (86.38.218.239), with MariaDB holding users, NAS clients,
# accounting and the post-auth log. daloRADIUS (../daloradius) manages it.
#
# The config is the package's stock raddb plus ./raddb.patch, which carries
# the same changes the old host made to its stock config (SQL on MySQL, NAS
# clients read from the database) and three of its own:
#
#   - No EAP. The old host loaded it with FreeRADIUS's expired example
#     certificate. Nothing uses it: the only client is the hotspot portal,
#     which sends plain MS-CHAPv2, and no UniFi network is WPA-Enterprise.
#   - auth_log on, so every login request is kept with its device address and
#     access point, which the post-auth table does not record. MS-CHAP
#     challenge/response is stripped from it; it is crackable offline.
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

        rm mods-enabled/eap sites-enabled/inner-tunnel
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

  systemd.services.freeradius = {
    # NAS clients are loaded from the database at startup.
    requires = [ "mysql.service" ];
    after = [ "mysql.service" ];

    # The old host ran in UTC and its 11 months of records are UTC. %S in the
    # SQL queries is formatted in this process's local time, and this host is
    # not on UTC.
    environment.TZ = "UTC";

    serviceConfig.RuntimeDirectory = "radiusd";
  };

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

  # The detail and auth_log files: every packet, one file per day. The old
  # host never cleaned them up (1.5 GB in 11 months).
  systemd.tmpfiles.settings."10-radius-detail"."/var/log/radius/radacct".e.age = "90d";
}
