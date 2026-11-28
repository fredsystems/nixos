# The two Reolink cameras, the doorbell and the front door (owner,
# 2026-11-28), through the official reolink integration, alongside Frigate
# rather than instead of it: Frigate (nvrhub) records them and the
# Hikvisions and does the object detection, and its restreams are what
# Home Assistant and HomeKit show. This integration adds what only the
# cameras know: the doorbell press, their own person/vehicle/animal
# detection, and their lights and settings.
#
# The integration talks to each camera's HTTP API and Baichuan push (TCP
# 9000), not RTSP, and logs in with the same account Frigate uses (the
# Reolinks share the Hikvisions' username and password; ../../../nvrhub/
# frigate.nix). Checked with reolink-aio from the LAN: both log in.
{ config, lib, ... }:
let
  reconciler = [ "home-assistant-reconciler.service" ];

  # Name -> address, as in Frigate's camera table on nvrhub.
  cameras = {
    doorbell = "192.168.31.27";
    front_door = "192.168.31.38";
  };
in
{
  services.home-assistant.extraComponents = [ "reolink" ];

  services.home-assistant-reconciler = {
    secrets = {
      camera-username = config.sops.secrets."cameras/username".path;
      camera-password = config.sops.secrets."cameras/password".path;
    };

    integrations = lib.mapAttrs' (
      name: host:
      lib.nameValuePair "reolink-${name}" {
        domain = "reolink";
        steps.user = {
          inherit host;
          username._secret = "camera-username";
          password._secret = "camera-password";
        };
      }
    ) cameras;
  };

  sops.secrets = {
    "cameras/username".restartUnits = reconciler;
    "cameras/password".restartUnits = reconciler;
  };
}
