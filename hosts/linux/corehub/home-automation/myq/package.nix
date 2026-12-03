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

  # Firebase push for door state changes, required from 0.2.24.
  dependencies = with home-assistant.python3Packages; [ firebase-messaging ];

  meta = {
    description = "Community-maintained MyQ integration for Home Assistant";
    homepage = "https://github.com/bvdcode/home-assistant-myq";
    license = lib.licenses.mit;
  };
}
