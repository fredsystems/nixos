# The MyQ custom integration (bvdcode), for the Chamberlain garage door
# opener, which is not linked into Alarm.com. MyQ was removed from Home
# Assistant core. Built as ../custom-component.nix describes.
{
  callPackage,
  home-assistant,
  lib,
}:
callPackage ../custom-component.nix { } {
  pinFile = ./pin.json;
  domain = "myq";

  # Up to 0.2.27 the release asset vendored these into _vendor/; from 0.2.28
  # the integration requires them as Python packages, and neither is in
  # nixpkgs, so both are packaged alongside it. Firebase push for door state
  # changes comes with myqcloud now, which requires it in turn.
  dependencies = [
    (home-assistant.python3Packages.callPackage ./myqcloud.nix { })
    (home-assistant.python3Packages.callPackage ./tendcam.nix { })
  ];

  meta = {
    description = "Community-maintained MyQ integration for Home Assistant";
    homepage = "https://github.com/bvdcode/home-assistant-myq";
    license = lib.licenses.mit;
  };
}
