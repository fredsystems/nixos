{ config, inputs, ... }:
let
  unstablePkgs = import inputs.nixpkgs {
    inherit (config.nixpkgs.hostPlatform) system;
    inherit (config.nixpkgs) overlays config;
  };
in
{
  environment.systemPackages = [ unstablePkgs.hello ];
}
