{ config, pkgs, ... }:
# daloRADIUS's operator UI for ../radius, at https://radius.zabnatca.org.
#
# On the old host it was plain HTTP on :8888, with a self-service user portal
# on :888. The user portal is deliberately not carried over.
#
# It reaches MariaDB over the local socket as the daloradius system user, so
# it has no database password.
#
# Two oneshots run before PHP-FPM, and it does not start if either fails
# (FreeRADIUS is unaffected, so logins carry on):
#
#   daloradius-config   The settings file is state, not Nix: the UI rewrites
#                       it from its config pages. This seeds it from the
#                       release's sample plus ./settings-overrides.php, or adds
#                       keys a newer release introduced, never changing
#                       existing values.
#   daloradius-migrate  Seeds daloRADIUS's tables on a fresh install, then
#                       applies upstream's SQL migrations once each, recorded
#                       in daloradius_migrations, after dumping the database to
#                       ${stateDir}/backups. An upgrade is a source.json bump and
#                       a deploy. A migration that is not SQL fails the
#                       package build until someone reviews it
#                       (./package.nix). The seeding lives here rather than in
#                       ../radius's initialDatabases so a release never changes
#                       mysql.service, which would restart MariaDB and
#                       FreeRADIUS on every bump.
#
# Rolling back an upgrade is the previous source.json plus restoring only
# daloRADIUS's own tables (operators*, userinfo) and daloradius_migrations from
# the dump. Without the last, the restored tables predate migrations that are
# still recorded as applied, and the next upgrade would skip them. Leave the
# rest: FreeRADIUS has kept writing radacct and radpostauth since, and those
# migrations only add indexes there.
let
  inherit (import ../nginx-harden.nix) hardenPhpVhost;

  package = pkgs.callPackage ./package.nix { };

  stateDir = "/var/lib/daloradius";

  # The version upstream's own image is built on (Debian 13).
  php = pkgs.php84;

  # The pinned release's sample settings with ./settings-overrides.php applied:
  # a release that adds keys changes this, which reruns daloradius-config and
  # carries them into the live file.
  seedConfig =
    pkgs.runCommand "daloradius.conf.php"
      {
        nativeBuildInputs = [
          pkgs.gawk
          php
        ];
      }
      ''
        gawk '
          match($0, /^[[:space:]]*\$configValues\[\x27([A-Z0-9_]+)\x27\][[:space:]]*=.*;[[:space:]]*$/, m) {
            if (FNR == NR) { override[m[1]] = $0; next }
            if (m[1] in override) { print override[m[1]]; used[m[1]] = 1; next }
          }
          FNR == NR { next }
          { print }
          END {
            for (k in override) if (!(k in used)) { print "override for " k " has no key in the sample" > "/dev/stderr"; bad = 1 }
            exit bad
          }
        ' ${./settings-overrides.php} \
          ${package}/app/common/includes/daloradius.conf.php.sample > $out
        php -l $out
      '';

  configScript = pkgs.writeShellApplication {
    name = "daloradius-config";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      php
    ];
    text = builtins.readFile ./config.sh;
  };

  migrateScript = pkgs.writeShellApplication {
    name = "daloradius-migrate";
    runtimeInputs = [
      config.services.mysql.package
      pkgs.coreutils
      pkgs.findutils
      pkgs.gzip
    ];
    text = builtins.readFile ./migrate.sh;
  };

  # Both act on daloRADIUS's own state as its own user.
  stateService = {
    before = [ "phpfpm-daloradius.service" ];
    requiredBy = [ "phpfpm-daloradius.service" ];
    after = [ "systemd-tmpfiles-setup.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      User = "daloradius";
      Group = "daloradius";
      UMask = "0027";
    };
  };

  pool = config.services.phpfpm.pools.daloradius;
in
{
  imports = [ ./logs.nix ];

  users = {
    users.daloradius = {
      isSystemUser = true;
      group = "daloradius";
    };
    groups.daloradius = { };
  };

  systemd = {
    tmpfiles.settings."10-daloradius" = {
      ${stateDir}.d = {
        user = "daloradius";
        group = "daloradius";
        mode = "0750";
      };
      "${stateDir}/var".d = {
        user = "daloradius";
        group = "daloradius";
        mode = "0750";
      };
      "${stateDir}/var/log".d = {
        user = "daloradius";
        group = "daloradius";
        mode = "0750";
      };
      "${stateDir}/var/backup".d = {
        user = "daloradius";
        group = "daloradius";
        mode = "0750";
      };
      # Stable across upgrades, unlike the store path it points at; the
      # settings file stores this path.
      "${stateDir}/templates"."L+".argument = "${package}/app/common/templates";
      "${stateDir}/backups".d = {
        user = "daloradius";
        group = "daloradius";
        mode = "0700";
      };
    };

    services = {
      daloradius-config = stateService // {
        description = "Seed or extend daloRADIUS's settings file";
        environment = {
          SEED = "${seedConfig}";
          LIVE = "${stateDir}/daloradius.conf.php";
          TEMPLATES = "${stateDir}/templates";
        };
        serviceConfig = stateService.serviceConfig // {
          ExecStart = "${configScript}/bin/daloradius-config";
        };
      };

      daloradius-migrate = stateService // {
        description = "Apply daloRADIUS database migrations";
        requires = [ "mysql.service" ];
        after = stateService.after ++ [ "mysql.service" ];
        environment = {
          SCHEMA = "${package.schema}";
          MIGRATIONS_DIR = package.migrationsDir;
          INDEX_SCRIPT = package.indexScript;
          TABLE_SQL = "${./migrations-table.sql}";
          BACKUP_DIR = "${stateDir}/backups";
          KEEP = "5";
        };
        serviceConfig = stateService.serviceConfig // {
          ExecStart = "${migrateScript}/bin/daloradius-migrate";
        };
      };

      # A new release must not be served by workers started against the old
      # one, nor before its migrations have run.
      phpfpm-daloradius.restartTriggers = [ package ];
    };
  };

  services = {
    mysql.ensureUsers = [
      {
        name = "daloradius";
        ensurePermissions."radius.*" = "ALL PRIVILEGES";
      }
    ];

    phpfpm.pools.daloradius = {
      user = "daloradius";
      group = "daloradius";
      phpPackage = php;

      phpOptions = {
        "pdo_mysql.default_socket" = "/run/mysqld/mysqld.sock";
        "mysqli.default_socket" = "/run/mysqld/mysqld.sock";
        # Its timestamps come from the database, which is UTC (see ../radius).
        "date.timezone" = "UTC";
        expose_php = false;
        log_errors = true;
        display_errors = false;
      };

      settings = {
        # PHP errors to the journal, under phpfpm-daloradius.service.
        "catch_workers_output" = true;
        "decorate_workers_output" = false;
        "listen.owner" = config.services.nginx.user;
        "listen.group" = config.services.nginx.group;
        "pm" = "ondemand";
        "pm.max_children" = 4;
        "pm.process_idle_timeout" = "60s";
      };
    };

    nginx.virtualHosts."radius.zabnatca.org" = {
      forceSSL = true;
      enableACME = true;

      root = "${package}/app/operators";

      locations = {
        "/".index = "index.php";

        # Node-monitoring telemetry, authenticated by a shared key instead of
        # an operator session, and the key is upstream's default (sillykey)
        # unless changed in the UI. Nothing here reports to it.
        "= /heartbeat.php".return = "404";

        "~ \\.php$".extraConfig = ''
          try_files $uri =404;
          fastcgi_pass unix:${pool.socket};
          include ${config.services.nginx.package}/conf/fastcgi.conf;
        '';
      };

      extraConfig = hardenPhpVhost "";
    };
  };
}
