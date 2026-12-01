{
  lib,
  config,
  ...
}:

let
  verbose_name = config.shared.user.fullName;
  github_email = config.shared.user.email;

  yubikeyMap = {
    "13380413" = "~/.ssh/id_ed25519_sk.pub";
    "35681557" = "~/.ssh/id_ed25519_sk_github.pub";
  };

  yubikeyMapText = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (serial: key: "${serial} ${key}") yubikeyMap
  );
in
{
  ##########################################################################
  ## Shared Home-Manager module imports
  ##########################################################################
  # catppuccin's and nixvim's home-manager modules are wired by the builders
  # through home-manager.sharedModules (see ./home-catppuccin.nix).
  imports = [
    ../../modules/base/home-base.nix
  ];

  ##########################################################################
  ## catppuccin (home-manager)
  ##########################################################################
  # `autoEnable` lets catppuccin enrol every port it supports and suppresses
  # the "catppuccin/nix will soon auto enroll ports" warning at the
  # home-manager profile level.
  catppuccin = {
    enable = true;
    flavor = "mocha";
    accent = "mauve";
    autoEnable = true;

    # `sources` depends on which catppuccin input this host uses; see
    # ./home-catppuccin.nix.
  };

  ##########################################################################
  ## .gitconfig — fully generated
  ##########################################################################
  home.file.".gitconfig".text = import ../../modules/lib/gitconfig-template.nix {
    name = verbose_name;
    email = github_email;
  };

  home.file.".config/git/yubikey-map" = {
    text = yubikeyMapText + "\n";
  };
}
