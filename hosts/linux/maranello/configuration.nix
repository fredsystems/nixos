{
  pkgs,
  config,
  lib,
  ...
}:
let
  user = config.shared.user.name;
  monitors = import ./monitors.nix;
in
{
  imports = [
    ./hardware-configuration.nix
    ../../../profiles/desktop.nix

    # Log shipping to Loki, and (via monitoring.alloy.remoteWrite below) node
    # metrics. Imported per-host rather than from the desktop profile because
    # Daytona, the roaming laptop, carries its own inline alloy config
    # (f8081793) and pulling this module in there would define services.alloy
    # twice.
    #
    # Without this, maranello was the only host in the fleet whose logs existed
    # nowhere but its own journal, and that journal is size-bound: measured at
    # 8 days of retention against a 30-day policy, because SystemMaxUse=1G
    # binds long before MaxRetentionSec=30day.
    ../../../modules/monitoring/agent/alloy.nix

    # Tailnet membership, so this machine can reach fredvps's sshd (and so
    # deploy it) by its tailnet name.
    #
    # Unlike Daytona there is no --accept-routes and no route gating: this
    # machine is always on the home LAN, so corehub's advertised
    # 192.168.31.0/24 is a network it is already directly attached to.
    ../../../modules/services/tailscale
  ];

  # Push node metrics rather than being scraped.
  #
  # maranello is stationary and was scraped at maranello.local:9100 like a
  # server, but unlike a server it has no `<host>.local` AdGuard rewrite on
  # corehub -- the rewrite table there covers servers only -- so that pull
  # resolved through mDNS. On 2026-12-26 avahi here died on a stale PID file
  # and stayed dead for 13 hours; node_exporter served metrics to anyone who
  # asked for 192.168.31.26:9100 the whole time, but the master could not
  # resolve the name, so the fleet dashboard showed the host as down.
  #
  # Pushing takes name resolution out of the path. The label set is unchanged
  # (instance stays "maranello.local:9100"), so history is continuous.
  monitoring.alloy.remoteWrite.enable = true;

  # Hardware profile settings
  hardware-profile = {
    graphics.enable = true;
    logitech.enable = true;
  };

  profile.desktop.bluetooth.enable = true;

  # extra options
  ai = {
    enable = true;
    opencode.desktop.enable = true;

    local-llm.models = [
      "qwen3.6:latest"
      "gemma4:latest"
    ];
  };

  desktop = {
    enable_games = true;
    enable_streaming = true;

    # This desk has a second machine on it -- the Mac Studio, driving its own
    # monitor -- which until now meant a second keyboard and mouse taking up
    # space next to the first. maranello keeps the physical peripherals and
    # hands them over when the pointer leaves the right-hand edge.
    #
    # No `authorizedFingerprints` here, deliberately. Authorisation is checked
    # by the LISTENING side only (src/listen.rs verifies the peer certificate
    # against that list); the connecting side runs with
    # `insecure_skip_verify: true` (src/connect.rs). maranello only ever
    # initiates, so it has nothing to authorise -- the Mac Studio carries
    # maranello's fingerprint instead. Add the Mac's fingerprint here if this
    # ever becomes bidirectional.
    lan-mouse = {
      enable = true;
      clients = [
        {
          # Bonjour name. nix-darwin's networking.localHostName defaults to
          # networking.hostName, which flake/lib/mk-darwin-system.nix sets
          # from the directory name, so this tracks hosts/darwin/.
          hostname = "Freds-Mac-Studio.local";

          # Required, not an optimisation -- the hostname above does NOT
          # resolve on its own. lan-mouse builds its own hickory-resolver
          # (src/dns.rs) and calls lookup_ip directly, which never consults
          # NSS, so avahi/nssmdns4 is bypassed and `.local` is treated as an
          # ordinary DNS name: the observed failure is a query for
          # "freds-mac-studio.local.localdomain" against the LAN nameserver.
          # `avahi-resolve` and `getent ahosts` both answer 192.168.31.103
          # for this name; lan-mouse simply is not asking them.
          #
          # This wants a DHCP reservation on the router to stay true.
          ips = [ "192.168.31.103" ];

          # The Mac's monitor sits to the right of the 2x2 grid of 27" panels
          # described in ./monitors.nix. Note that the barrier spans the right
          # edge of the WHOLE layout, i.e. both DP-1 (top-right) and DP-3
          # (bottom-right) -- 2880px of it -- not just the panel the Mac is
          # level with.
          position = "right";
        }
      ];
    };
  };

  virtualization.libvirt.enable = true;

  boot = {
    kernelPackages = pkgs.linuxPackages_latest;

    kernelParams = [
      "usbcore.autosuspend=-1"
      "xhci_hcd.quirks=270336"
    ];

    initrd.kernelModules = [
      "usbhid"
      "hid_generic"
      "hid_logitech_hidpp"
      "hid_logitech_dj"
      "hid_apple" # optional but helpful for Keychron
    ];
  };

  services = {
    # Same 2x2 arrangement as the desktop session (./monitors.nix).
    displayManager.noctalia-greeter.settings.output =
      import ../../../modules/compositors/noctalia-greeter.nix
        {
          inherit lib monitors;
        };
  };

  sops.secrets = {
    "fred-yubi-maranello" = {
      sopsFile = ../../../modules/secrets/desktop/pam-u2f.yaml;
      path = "/home/${user}/.config/Yubico/u2f_keys";
      owner = user;
      mode = "0600";
    };
  };

  networking = {
    firewall.allowedTCPPorts = [
      3000
      6969
    ];
    hostName = "maranello";
  };
}
