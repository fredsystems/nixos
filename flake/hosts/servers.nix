# Server node definitions — single source of truth.
#
# Drives BOTH nixosConfigurations and the colmena topology.
# stateVersion, extraUsers, channel inputs, and deployment metadata
# all live here — one edit propagates everywhere.
#
# To add a server:
#   1. Create hosts/linux/<name>/configuration.nix
#   2. Add one entry below — everything else is derived.
#
# Per-entry fields (all optional — defaults shown):
#   stateVersion         – REQUIRED, no default (see flake/lib/mk-system.nix)
#   extraUsers           = []
#   hmModules            = []
#   extraModules         = []
#   diskConfig           = <none>  (path to a disko layout; adds the disko
#                                   module. Required for nixos-anywhere)
#   pkgsInput            = nixpkgs-stable        (from inputs)
#   hmInput              = home-manager-stable   (from inputs)
#   catppuccinInput      = catppuccin-stable      (from inputs)
#   sopsNixInput         = sops-nix-stable        (from inputs)
#   nixYaziPluginsInput  = nix-yazi-plugins-stable (from inputs)
#   targetHost           = "<name>.local"         (colmena SSH target)
#   targetPort           = 22                     (colmena SSH port)
#   tags                 = []                     (colmena node tags)
#   allowLocalDeployment = false                  (colmena)
{
  # LAN hosts target their literal address rather than the "<name>.local"
  # default: .local only resolves on the LAN itself (mDNS, or corehub's AdGuard
  # rewrites), never over Tailscale, while the address is reachable from both
  # via corehub's advertised 192.168.31.0/24 route. Keep these in sync with
  # lanHosts in hosts/linux/corehub/configuration.nix.
  fredhub = {
    stateVersion = "25.11";
    targetHost = "192.168.31.14";
    tags = [ "hub" ];
    allowLocalDeployment = true;
  };

  fredvps = {
    stateVersion = "25.05";
    extraUsers = [ "nik" ];
    extraModules = [
      {
        home-manager.users.nik = {
          imports = [
            ../../hosts/linux/fredvps/nik-home.nix
          ];
        };
      }
    ];
    # The tailnet name, not fredclausen.com, so sshd does not have to be open to
    # the internet for deploys to work. Whatever deploys this node has to be on
    # the tailnet itself. A name rather than the address, to survive a re-IP.
    targetHost = "fredvps.tailc21fc7.ts.net";
    targetPort = 2269;
    tags = [ "vps" ];
  };

  acarshub = {
    stateVersion = "24.11";
    targetHost = "192.168.31.24";
    tags = [ "adsb" ];
  };

  vdlmhub = {
    stateVersion = "24.11";
    targetHost = "192.168.31.23";
    tags = [ "adsb" ];
  };

  hfdlhub1 = {
    stateVersion = "24.11";
    targetHost = "192.168.31.19";
    tags = [ "hfdl" ];
  };

  hfdlhub2 = {
    stateVersion = "24.11";
    targetHost = "192.168.31.17";
    tags = [ "hfdl" ];
  };

  nvrhub = {
    stateVersion = "26.05";
    # Freshly provisioned; mDNS/AdGuard resolution for nvrhub.local is only
    # published once this host has deployed once, so colmena targets the
    # literal LAN address until then.
    targetHost = "192.168.31.179";
    tags = [ "nvr" ];
  };

  # Plan 05: sdrhub's replacements. Both are installed with nixos-anywhere,
  # hence diskConfig. targetHost is set to the literal LAN address at install
  # (5.3), for the same reason as nvrhub.
  adsbhub = {
    stateVersion = "26.05";
    diskConfig = ../../hosts/linux/adsbhub/disk-config.nix;
    targetHost = "192.168.31.206";
    tags = [ "adsb" ];
  };

  corehub = {
    stateVersion = "26.05";
    diskConfig = ../../hosts/linux/corehub/disk-config.nix;
    # sdrhub's old address, taken over at the 5.7 cutover; every LAN host's
    # DNS, Loki and Prometheus remote-write point at it.
    targetHost = "192.168.31.20";
    tags = [ "core" ];
  };
}
