{ inputs, pkgs, ... }:
let
  unstablePkgs = import inputs.nixpkgs {
    inherit (pkgs.stdenv.hostPlatform) system;
    inherit (pkgs) overlays;
  };
in
{
  environment.systemPackages = [ unstablePkgs.hello ];
}
