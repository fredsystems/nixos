{ inputs, pkgs, ... }:
let
  unstablePkgs = import inputs.nixpkgs {
    inherit (pkgs.stdenv.hostPlatform) system;
    inherit (pkgs) overlays config;
  };
in
{
  environment.systemPackages = [ unstablePkgs.hello ];
}
