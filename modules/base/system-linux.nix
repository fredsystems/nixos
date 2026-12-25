# modules/base/system-linux.nix
#
# Linux-only half of modules/base/system.nix: imported only by
# flake/lib/mk-system.nix. mk-darwin-system.nix imports
# modules/base/system-darwin.nix instead. Both builders still import
# modules/base/system.nix for the config shared by both OSes.
#
# Applied by mk-system.nix as `import ./system-linux.nix { inherit isDesktop; }`
# and passed on to features/default.nix; see that file for why.
{
  isDesktop ? false,
}:
{
  config,
  ...
}:
{
  # catppuccin's NixOS module is wired by mk-system.nix, from the channel it
  # chooses for this host.
  imports = [
    (import ../../features { inherit isDesktop; })
    ../../modules/base/user.nix
    ../../modules/system/kernel-pin.nix
    ./catppuccin.nix
    ./journald.nix
  ];

  nix.extraOptions = ''
    !include ${config.sops.templates."nix-access-tokens.conf".path}
  '';

  security.sudo.wheelNeedsPassword = false;

  # freminal advertises TERM=xterm-freminal. Desktops already get the entry
  # from the Home Manager package, but only in the user's profile; installing
  # it system-wide covers root login shells, services, detached tmux servers
  # and ssh sessions arriving from a freminal pane (the servers' case).
  programs.freminal.terminfo.enable = true;

  sops.secrets.github_pat.sopsFile = ../secrets/nix/github-pat.yaml;

  sops.templates."nix-access-tokens.conf".content = ''
    access-tokens = github.com=${config.sops.placeholder.github_pat}
  '';

  # The goModules fixed-output derivation in nixpkgs includes "GOPROXY" in
  # impureEnvVars, meaning it inherits GOPROXY from the Nix daemon's environment.
  #
  # This is a fallback LIST, and `|` (not `,`) makes Go move to the next entry
  # on ANY error, not just 404/410, so one bad mirror still reaches the rest.
  # A single entry is not safe: mirrors.aliyun.com/goproxy/ alone served
  # TRUNCATED zips -- HTTP 200, content-type application/zip, a content-length
  # matching the short body -- for testcontainers-go v0.45.0 (1.0 MB of 10.4),
  # ntcharts v0.5.2 (2.3 MB of 3.9) and sahilm/fuzzy v0.1.1 (2.6 MB of 3.4),
  # which failed the g5a 0.1.30 vendor fetch with "zip: not a valid zip file"
  # (#3481) and, before the mirror backfilled them, with plain 404s.
  #
  # proxy.golang.org goes first because it is authoritative and because the
  # pins themselves are computed against it: scripts/update-g5a.sh and the
  # other vendorHash updaters run on GitHub-hosted runners, where GOPROXY is
  # the default. Fetching through a mirror that can serve different bytes than
  # the proxy the hash was computed on is the failure above. The GCS redirect
  # (proxy-golang-org-prod) that is geo-restricted ("not available in your
  # location") on this network is no longer in the path -- proxy.golang.org
  # now serves module zips directly -- but the mirrors stay in the list as a
  # fallback in case it returns. goproxy.cn has its own storage for most
  # modules and falls back to the same GCS bucket for uncached entries, so it
  # sits after aliyun, which is backed by Alibaba Cloud OSS instead.
  systemd.services.nix-daemon.environment = {
    GOPROXY = "https://proxy.golang.org|https://mirrors.aliyun.com/goproxy/|https://goproxy.cn|direct";
    GONOSUMDB = "*";
  };
}
