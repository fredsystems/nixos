{ config, ... }:
# freminal.com, the website for the freminal terminal emulator
# (github.com/fredsystems/freminal-website). freminal.dev, freminal.org and
# freminal.app redirect here from nginx.nix.
#
# The image is nginx-unprivileged serving a prebuilt Astro site: no state, no
# writable paths, UID 101, listening on 8080. Its Dockerfile asks for a
# read-only root, a tmpfs on /tmp and no capabilities, which is what the
# container below runs with. Everything the site shows is baked into the image
# from data freminal publishes with each release and nightly, so a new image
# (followed by Renovate's digest pin) is how new docs reach the site.
let
  inherit (import ./nginx-harden.nix) hardenVhost;

  # Loopback only; nginx fronts it.
  sitePort = 8092;
in
{
  services.nginx.virtualHosts."freminal.com" = {
    forceSSL = true;
    enableACME = true;
    serverAliases = [ "www.freminal.com" ];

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
      name = "freminal-site";
      image = config.shared.dockerImages.freminalSite;

      tmpfs = [ "/tmp" ];
      extraDockerArgs = "--read-only --cap-drop ALL --security-opt no-new-privileges";

      ports = [ "127.0.0.1:${toString sitePort}:8080" ];
    }
  ];
}
