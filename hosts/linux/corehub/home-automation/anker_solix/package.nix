# The Anker Solix integration, which vendors its own Anker cloud and MQTT
# client (custom_components/anker_solix/solixapi), so the only Python it needs
# from nixpkgs is aiofiles and paho-mqtt. Built as ../custom-component.nix
# describes; its releases are tagged with the bare version, hence the pin's
# empty `tagPrefix`.
{
  callPackage,
  home-assistant,
  lib,
}:
callPackage ../custom-component.nix { } {
  pinFile = ./pin.json;
  domain = "anker_solix";

  dependencies = with home-assistant.python3Packages; [
    aiofiles
    paho-mqtt
  ];

  meta = {
    description = "Anker Solix integration for Home Assistant, covering the Prime Charger";
    homepage = "https://github.com/thomluther/ha-anker-solix";
    license = lib.licenses.mit;
  };
}
