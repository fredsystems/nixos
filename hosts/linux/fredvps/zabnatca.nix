{ config, ... }:
# zabnatca.org's WordPress site, migrated from its old VPS (86.38.218.239).
#
# Image pins are in modules/data/docker-image-pins.nix. The WordPress image
# only sets PHP and Apache; WordPress core updates itself inside
# /opt/zabnatca/wordpress. MySQL upgrades its data directory in place on the
# first start of a newer version and cannot be started by an older one
# afterwards, so a MySQL bump needs a stopped-container backup of
# /opt/zabnatca/wordpress-db to be reversible.
#
# The old host's other service, daloRADIUS, is ./daloradius, at
# https://radius.zabnatca.org rather than the old :8888/:888 ports.
#
# The database is not a copy of the old data directory. It is initialised
# fresh from the env below and loaded from a `mysqldump` of the old host, so
# the `zab` password here is new and lives only in sops.
let
  inherit (import ../../../modules/services/mk-container-secret.nix)
    mkContainerSecret
    ;
  inherit (import ./nginx-harden.nix) hardenPhpVhost;

  dataDir = "/opt/zabnatca";

  # Loopback only; nginx.nix fronts it.
  wordpressPort = 8090;
in
{
  services.nginx.virtualHosts = {
    "zabnatca.org" = {
      forceSSL = true;
      enableACME = true;
      serverAliases = [ "www.zabnatca.org" ];

      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString wordpressPort}";
        extraConfig = ''
          client_max_body_size 64m;
        '';
      };

      extraConfig = hardenPhpVhost "";
    };

    # A second name for the site. On the old host it proxied to the same
    # WordPress, which 301'd its home page to zabnatca.org (the configured
    # home URL) and served deep links under this name. A redirect that keeps
    # the path reaches the same pages, and needs no change when zabnatca.org
    # moves.
    "natca.cloud" = {
      forceSSL = true;
      enableACME = true;
      serverAliases = [ "www.natca.cloud" ];

      globalRedirect = "zabnatca.org";
      # The PHP guard even though nothing here runs PHP: wp-admin and
      # wp-login.php were real pages under this name, and the default guard
      # 444s them, which the nginx-probe jail turns into a host-wide ban.
      extraConfig = hardenPhpVhost "";
    };
  };

  systemd.tmpfiles.rules = [
    "d ${dataDir} 0755 root root -"
    # 33 is www-data inside the wordpress image, 999 is mysql inside the
    # mysql image. Neither exists on the host.
    "d ${dataDir}/wordpress 0755 33 33 -"
    "d ${dataDir}/wordpress-db 0750 999 999 -"
  ];

  sops.secrets = {
    "docker/fredvps/zabnatca-db.env" = mkContainerSecret "zabnatca-db" // {
      sopsFile = ../../../modules/secrets/services/zabnatca.yaml;
    };

    "docker/fredvps/zabnatca-wordpress.env" = mkContainerSecret "zabnatca-wordpress" // {
      sopsFile = ../../../modules/secrets/services/zabnatca.yaml;
    };
  };

  services.adsb.containers = [
    {
      name = "zabnatca-db";
      image = config.shared.dockerImages.zabnatcaMysql;

      # Only read on first start against an empty data directory.
      environment = {
        MYSQL_DATABASE = "zabnatca";
        MYSQL_USER = "zab";
        MYSQL_RANDOM_ROOT_PASSWORD = "yes";
      };
      environmentFiles = [ config.sops.secrets."docker/fredvps/zabnatca-db.env".path ];

      volumes = [ "${dataDir}/wordpress-db:/var/lib/mysql" ];

      # No ports: WordPress reaches it by name on adsbnet.
      #
      # Memory caps. On the old host this image sat at 570 MB for a 3 MB
      # database, almost all of it performance_schema and the default 128 MB
      # buffer pool. Capped, it runs at about 230 MB here.
      exec = "--performance-schema=OFF --innodb-buffer-pool-size=32M --max-connections=30";
    }
    {
      name = "zabnatca-wordpress";
      image = config.shared.dockerImages.zabnatcaWordpress;
      dependsOn = [ "zabnatca-db" ];

      environment = {
        WORDPRESS_DB_HOST = "zabnatca-db";
        WORDPRESS_DB_USER = "zab";
        WORDPRESS_DB_NAME = "zabnatca";
      };
      environmentFiles = [ config.sops.secrets."docker/fredvps/zabnatca-wordpress.env".path ];

      # Copied verbatim from the old host, wp-config.php included: its auth
      # keys and salts are baked in as fallbacks there, not set from env.
      volumes = [ "${dataDir}/wordpress:/var/www/html" ];

      ports = [ "127.0.0.1:${toString wordpressPort}:80" ];
    }
  ];
}
