# The Apple TV (owner, 2026-11-28), a media player and remote through the
# official apple_tv integration. Home Assistant discovers it on the LAN, and
# pairing needs the PIN the TV shows, so the entry is made by hand, once, in
# Settings > Devices & Services; keepDomains stops the reconciler pruning it
# as undeclared. It also found the living room HomePod, paired the same way.
#
# Both are named and placed here by MAC address (their device identifier),
# with entity IDs set by unique ID; each device's entities share one unique ID
# across domains.
let
  player = mac: id: name: {
    identifier = [
      "apple_tv"
      mac
    ];
    inherit name;
    area = "Living Room";
    entities = [
      {
        domain = "media_player";
        uniqueId = mac;
        entityId = "media_player.${id}";
        nameFromDevice = true;
      }
      {
        domain = "remote";
        uniqueId = mac;
        entityId = "remote.${id}";
        nameFromDevice = true;
      }
    ];
  };
in
{
  services.home-assistant.extraComponents = [ "apple_tv" ];

  services.home-assistant-reconciler = {
    keepDomains = [ "apple_tv" ];

    devices = [
      (player "C2:5C:EA:DB:BC:E7" "apple_tv" "Apple TV")
      (player "CA:A5:22:45:DF:FC" "living_room_homepod" "Living Room HomePod")
    ];
  };
}
