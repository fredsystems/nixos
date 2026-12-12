{ config, pkgs, ... }:
# daloRADIUS's operator UI for ../radius, at https://radius.zabnatca.org.
#
# On the old host it was plain HTTP on :8888, with a self-service user portal
# on :888. The user portal is deliberately not carried over.
#
# It reaches MariaDB over the local socket as the daloradius system user, so
# it has no database password. Its settings file is state, not Nix: the UI
# rewrites it from its config pages. ./daloradius.conf.php seeds it once.
let
  inherit (import ../nginx-harden.nix) hardenPhpVhost;

  package = pkgs.callPackage ./package.nix { };

  stateDir = "/var/lib/daloradius";

  seedConfig = pkgs.replaceVars ./daloradius.conf.php {
    templates = "${package}/app/common/templates";
  };

  pool = config.services.phpfpm.pools.daloradius;
in
{
  users = {
    users.daloradius = {
      isSystemUser = true;
      group = "daloradius";
    };
    groups.daloradius = { };
  };

  systemd.tmpfiles.settings."10-daloradius" = {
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
  };

  # Only if absent, so the UI's own edits survive deploys.
  systemd.services.daloradius-seed-config = {
    description = "Seed daloRADIUS settings file";
    wantedBy = [ "phpfpm-daloradius.service" ];
    before = [ "phpfpm-daloradius.service" ];
    after = [ "systemd-tmpfiles-setup.service" ];
    unitConfig.ConditionPathExists = "!${stateDir}/daloradius.conf.php";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.coreutils}/bin/install -m 0640 -o daloradius -g daloradius ${seedConfig} ${stateDir}/daloradius.conf.php";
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

      # Oldest PHP in nixpkgs; the old host ran 8.1.
      phpPackage = pkgs.php83;

      phpOptions = {
        include_path = ".:${package.pearLibs}";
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
