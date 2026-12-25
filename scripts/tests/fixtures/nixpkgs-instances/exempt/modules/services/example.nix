{ inputs, ... }:
let
  # nixpkgs-instance-exempt: the bootstrap set must be pristine, because the
  # overlays under test are the thing being compared against it.
  pristine = import inputs.nixpkgs { system = "x86_64-linux"; };
in
{
  environment.systemPackages = [ pristine.hello ];
}
