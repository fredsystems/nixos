{ config, ... }:
# The new static zabnatca.org site (github.com/fredsystems/zabnatca-site),
# served at newsite.zabnatca.org and newsite.natca.cloud for testing next to
# the live WordPress site in ./zabnatca.nix, which it does not touch.
#
# The image is nginx-unprivileged serving a prebuilt Astro site: no state, no
# writable paths, UID 101, listening on 8080. Its Dockerfile asks for a
# read-only root, a tmpfs on /tmp and no capabilities, which is what the
# container below runs with.
let
  inherit (import ./nginx-harden.nix) hardenVhost;

  # Loopback only; nginx fronts it.
  sitePort = 8091;
in
{
  services.nginx.virtualHosts."newsite.zabnatca.org" = {
    forceSSL = true;
    enableACME = true;
    serverAliases = [ "newsite.natca.cloud" ];

    locations."/" = {
      proxyPass = "http://127.0.0.1:${toString sitePort}";
      # The image sets these four itself, and hardenVhost adds them again at
      # the server level. Two copies of a header is ambiguous to a browser, so
      # the upstream's are dropped. Its X-Frame-Options DENY is still enforced
      # by frame-ancestors 'none' in the CSP it sends, which passes through.
      extraConfig = ''
        proxy_hide_header X-Frame-Options;
        proxy_hide_header X-Content-Type-Options;
        proxy_hide_header Referrer-Policy;
        proxy_hide_header Permissions-Policy;
      '';
    };

    extraConfig = hardenVhost "";
  };

  services.adsb.containers = [
    {
      name = "zabnatca-site";
      image = config.shared.dockerImages.zabnatcaSite;

      tmpfs = [ "/tmp" ];
      extraDockerArgs = "--read-only --cap-drop ALL --security-opt no-new-privileges";

      ports = [ "127.0.0.1:${toString sitePort}:8080" ];
    }
  ];
}
