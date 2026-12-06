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
#
# Each device keeps only what is listed below, renamed; the rest is
# disabled (keepEntities). Above all the integration's own camera entities
# are off, so Frigate stays the only thing pulling video: Reolinks allow few
# streams at once. The doorbell press is ./homekit.nix's doorbell.
{ config, lib, ... }:
let
  reconciler = [ "home-assistant-reconciler.service" ];

  # Name -> address, as in Frigate's camera table on nvrhub.
  cameras = {
    doorbell = "192.168.31.27";
    front_door = "192.168.31.38";
  };

  # A Reolink device, by its UID, with the entities it keeps: each is
  # <domain>.<id>_<suffix> unless it gives its own entityId, from unique ID
  # <uid>_<key>.
  device =
    {
      uid,
      name,
      id,
      area ? null,
      keep,
    }:
    let
      entities = map (e: {
        inherit (e) domain;
        uniqueId = "${uid}_${e.key}";
        entityId = e.entityId or "${e.domain}.${id}_${e.suffix}";
      }) keep;
    in
    {
      identifier = [
        "reolink"
        uid
      ];
      inherit name area entities;
      keepEntities = map (e: e.entityId) entities;
    };

  e = domain: key: suffix: { inherit domain key suffix; };

  # The cameras' own detection. Not their motion: Frigate's
  # binary_sensor.<camera>_motion already reports that.
  detection = [
    (e "binary_sensor" "0_person" "person")
    (e "binary_sensor" "0_vehicle" "vehicle")
    (e "binary_sensor" "0_pet" "animal")
    (e "siren" "0_siren" "siren")
    (e "update" "firmware" "firmware")
  ];
in
{
  services = {
    home-assistant = {
      extraComponents = [ "reolink" ];

      # When the doorbell last rang: the press sensor's last_changed is not it,
      # as a Home Assistant restart resets that too (a deploy showed "rang 2
      # minutes ago"). A trigger-based template sensor keeps its value across
      # restarts.
      config.template = [
        {
          triggers = [
            {
              trigger = "state";
              entity_id = "binary_sensor.doorbell_visitor";
              from = "off";
              to = "on";
            }
          ];
          sensor = [
            {
              name = "Doorbell last rang";
              unique_id = "doorbell_last_rang";
              device_class = "timestamp";
              icon = "mdi:doorbell";
              state = "{{ now().isoformat() }}";
            }
          ];
        }
      ];
    };

    home-assistant-reconciler = {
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

      devices = [
        (device {
          uid = "9527000MMWSP14XX";
          name = "Doorbell";
          id = "doorbell";
          area = "Front Porch";
          keep = detection ++ [
            # The press. ./homekit.nix links it to the Doorbell accessory.
            (e "binary_sensor" "0_visitor" "visitor")
            (e "select" "0_status_led" "led")
            (e "number" "0_volume_doorbell" "ring_volume")
            (e "switch" "0_doorbell_button_sound" "button_sound")
          ];
        })
        # The chime paired to the doorbell, a device of its own.
        (device {
          uid = "9527000MMWSP14XX_chime1066993834";
          name = "Doorbell Chime";
          id = "doorbell_chime";
          area = "Kitchen";
          keep = [
            (e "number" "volume" "volume")
            (e "select" "visitor_tone" "ringtone")
            (e "switch" "chime_led" "led")
          ];
        })
        # "Camera" in its IDs: front_door is the lock, and Alarm.com's sensor.
        (device {
          uid = "9527000LVMQN159R";
          name = "Front Door Camera";
          id = "front_door_camera";
          area = "Front Porch";
          keep = detection ++ [
            (e "select" "0_floodlight_mode" "floodlight_mode")
            # Its own accessory in Apple Home (./homekit.nix).
            {
              domain = "light";
              key = "0_floodlight";
              entityId = "light.front_door_floodlight";
            }
          ];
        })
      ];
    };
  };

  sops.secrets = {
    "cameras/username" = {
      sopsFile = ../../../../modules/secrets/home-automation/nvr.yaml;
      restartUnits = reconciler;
    };
    "cameras/password" = {
      sopsFile = ../../../../modules/secrets/home-automation/nvr.yaml;
      restartUnits = reconciler;
    };
  };
}
