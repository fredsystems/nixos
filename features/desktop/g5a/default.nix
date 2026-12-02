import ../../../modules/lib/mk-simple-package-module.nix {
  optionPath = "desktop.g5a";
  description = "g5a Grafana dashboard TUI";
  packages = pkgs: [ pkgs.g5a ];
}
