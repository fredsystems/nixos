{
  lib,
  pkgs,
  config,
  ...
}:
let
  allUsers = config.shared.allUsers;
  cfg = config.desktop.ventoy;
  # lib.getName of pkgs.ventoy-full-gtk (`ventoy-gtk3-<version>`).
  ventoyName = "ventoy-gtk3";
in
{
  options.desktop.ventoy = {
    enable = lib.mkEnableOption "Ventoy (GTK GUI plus the ventoy CLI)";
  };

  config = lib.mkIf cfg.enable {
    nixpkgsUnfree.allowed = [ ventoyName ];

    # nixpkgs marks Ventoy insecure because it ships prebuilt binary blobs
    # (https://github.com/NixOS/nixpkgs/issues/404663). That is a standing
    # property of the package, not a bug awaiting a fix, so it is accepted
    # here by name. `permittedInsecurePackages` would need the exact version
    # and break evaluation on every ventoy bump; it cannot read pkgs either,
    # since nixpkgs.config is what builds pkgs.
    #
    # This is a function, so a second definition anywhere in the fleet will
    # conflict. If another insecure package is ever needed, turn this into a
    # mergeable list option the way modules/base/nixpkgs-unfree.nix does.
    nixpkgs.config.allowInsecurePredicate = pkg: lib.getName pkg == ventoyName;

    users.users = lib.genAttrs allUsers (_: {
      packages = [ pkgs.ventoy-full-gtk ];
    });
  };
}
