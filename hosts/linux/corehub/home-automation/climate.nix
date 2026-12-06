# The ecobee thermostat (owner, 2026-11-28), through the official ecobee
# integration. Since Home Assistant 2026.3 it signs in with the ecobee.com
# account's email and password, no developer API key; the account has no
# MFA, so the reconciler creates the entry from sops, as for Sense
# (./energy.nix). If MFA is ever turned on, the flow's `mfa` step asks for a
# code and the reconciler fails the run saying so.
{ config, ... }:
let
  reconciler = [ "home-assistant-reconciler.service" ];

  # ecobee room sensor code -> where it really is. The app calls them
  # Office, Game Room and Bedroom respectively.
  roomSensors = [
    {
      code = "HYC7";
      id = "server_room";
      name = "Server Room";
      area = "Server Room";
    }
    {
      code = "HVZ8";
      id = "office";
      name = "Office";
      area = "Office";
    }
    {
      code = "KS3S";
      id = "master_bedroom";
      name = "Master Bedroom";
      area = "Master Bedroom";
    }
  ];

  # Home Assistant kept the temperature sensors in °F when its unit system
  # went to °C (./home-assistant.nix, `patches`): it pins a registered sensor
  # to the unit it had when that unit changes. Only a unit set on the sensor
  # overrides the pin.
  celsius = uniqueId: entityId: {
    domain = "sensor";
    inherit uniqueId entityId;
    unitOfMeasurement = "°C";
  };
in
{
  services.home-assistant.extraComponents = [ "ecobee" ];

  services.home-assistant-reconciler = {
    secrets = {
      ecobee-email = config.sops.secrets."home-assistant/ecobee/email".path;
      ecobee-password = config.sops.secrets."home-assistant/ecobee/password".path;
    };

    # No api_key: that selects the old developer-key flow.
    integrations.ecobee.steps.user = {
      username._secret = "ecobee-email";
      password._secret = "ecobee-password";
    };

    # The thermostat and its room sensors, by ecobee serial or sensor code.
    # The sensors' names in the ecobee app are not where they are (owner,
    # 2026-11-28); these are. "Office" is listed before "Game Room" so it
    # gives up the office_* entity IDs before the other takes them.
    devices = [
      {
        identifier = [
          "ecobee"
          "311059639469"
        ];
        name = "Main Floor";
        area = "Living Room";
        entities = [ (celsius "311059639469-ei:0-temperature" "sensor.main_floor_temperature") ];
      }
    ]
    ++ map (s: {
      identifier = [
        "ecobee"
        s.code
      ];
      inherit (s) name area;
      entities = [
        (celsius "${s.code}-temperature" "sensor.${s.id}_temperature")
        {
          domain = "binary_sensor";
          uniqueId = "${s.code}-occupancy";
          entityId = "binary_sensor.${s.id}_occupancy";
        }
      ];
    }) roomSensors;
  };

  sops.secrets = {
    "home-assistant/ecobee/email" = {
      sopsFile = ../../../../modules/secrets/home-automation/home-assistant.yaml;
      restartUnits = reconciler;
    };
    "home-assistant/ecobee/password" = {
      sopsFile = ../../../../modules/secrets/home-automation/home-assistant.yaml;
      restartUnits = reconciler;
    };
  };
}
