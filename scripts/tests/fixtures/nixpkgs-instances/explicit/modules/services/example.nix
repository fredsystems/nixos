{ inputs, pkgs, ... }:
let
  pinned = import inputs.nixpkgs-kernel {
    inherit (pkgs.stdenv.hostPlatform) system;
    inherit (pkgs) overlays;
    inherit (pkgs) config;
  };
in
{
  boot.kernelPackages = pinned.linuxPackages_latest;
}
