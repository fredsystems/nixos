{ inputs, ... }:
let
  # nixpkgs-instance-exempt:
  pristine = import inputs.nixpkgs { system = "x86_64-linux"; };
in
{
  environment.systemPackages = [ pristine.hello ];
}
