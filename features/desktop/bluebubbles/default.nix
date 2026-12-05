import ../../../modules/lib/mk-simple-package-module.nix {
  optionPath = "desktop.bluebubbles";
  description = "BlueBubbles iMessage client (server on the Mac Studio, Plan 17)";
  packages = pkgs: [ pkgs.bluebubbles ];
  # The app is Apache-2.0; nixpkgs marks it unfree for its bundled ObjectBox
  # core library, which is fetched as its own unfree derivation.
  unfree = [
    "bluebubbles"
    "objectbox-linux"
  ];
}
