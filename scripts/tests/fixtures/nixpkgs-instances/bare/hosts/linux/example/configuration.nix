{ config, inputs, ... }:
let
  unstablePkgs = import inputs.nixpkgs {
    inherit (config.nixpkgs.hostPlatform) system;
  };
in
{
  environment.systemPackages = [ unstablePkgs.hello ];
}
