# The Anker Prime chargers that run the infrastructure rack's servers and
# accessories over USB-C (owner, 2027-01-01). The integration is packaged here
# (./package.nix).
#
# THERE IS NO LOCAL PATH TO THESE CHARGERS
#
# The 250W Prime Charger (A2345) has no local API: its Wi-Fi talks only to
# Anker's cloud, over MQTT, and its Bluetooth stops advertising while it is
# bound to Wi-Fi. Monitoring it locally would mean unbinding it from the Anker
# app and putting a Bluetooth radio in range of the rack, which corehub has
# not got. So this is a cloud integration, by the nature of the hardware. The
# chargers keep charging when Anker's cloud or the WAN is down; only the
# readings stop, so nothing in the rack depends on it.
#
# WHY THIS INTEGRATION AND NOT A CHARGER-SPECIFIC ONE
#
# One config entry covers the whole Anker account, with every charger a device
# under it. The purpose-built alternatives take one entry per charger, which
# would mean one cloud session per charger on the same account, and the
# reconciler owns a domain outright rather than counting entries.
{ config, lib, ... }:
let
  reconciler = [ "home-assistant-reconciler.service" ];

  # The account's five 250W Prime Chargers (A2345), by the serial the
  # integration builds its device identifier from, with the name each one
  # carries in the Anker app (owner, 2027-01-01). Three of them run the
  # infrastructure rack; the other two are in the house.
  #
  # "<app name> Charger" rather than the app's bare name: two of them are
  # named after the room they sit in, and a device named after its own area
  # gives every entity below it an ID that reads as the area's
  # (sensor.living_room_c1_power).
  # How often each charger is asked to publish its status, in seconds
  # (0 to 300, in steps of 5). Nothing else makes the per-port readings
  # exist: see the automation below. 30 against a 60 second Api poll, which
  # is twice the resolution for what the rack draws at no great cost -- one
  # MQTT request per charger per half minute.
  statusInterval = 30;

  chargers = {
    AQLQJB1G22201940 = {
      name = "Infra Charger";
      area = "Server Room";
    };
    AQLQJB1F52602537 = {
      name = "HFDL Charger";
      area = "Server Room";
    };
    AQLQJB1F52602569 = {
      name = "Radios Charger";
      area = "Server Room";
    };
    AQLQJB1F52602031 = {
      name = "Living Room Charger";
      area = "Living Room";
    };
    AQLQJB1F52602572 = {
      name = "Bedroom Charger";
      area = "Master Bedroom";
    };
  };

  # Entity IDs follow the name each charger had when the integration first
  # created its entities, which is the Anker app's, not the name given in
  # `chargers` above: Home Assistant does not rebuild an entity ID when a
  # device is renamed by a user.
  intervalEntities = map (name: "number.${name}_mqtt_status_interval") [
    "infra"
    "hfdl"
    "radios"
    "living_room"
    "bedroom"
  ];
in
{
  services.home-assistant = {
    customComponents = [
      (config.services.home-assistant.unstablePkgs.callPackage ./package.nix { })
    ];

    # WITHOUT THIS THERE ARE NO PER-PORT READINGS AT ALL
    #
    # A charger publishes its status only when asked, and what does the
    # asking is a per-device interval that starts at 0, meaning never. The
    # port sensors are created from MQTT data and from nothing else (the
    # cloud Api carries none of it), so at 0 the integration comes up
    # healthy -- account connected, every charger's wifi_connection on --
    # with twelve diagnostic entities per charger and not one watt. That is
    # how it first deployed.
    #
    # The interval is an entity rather than a config-entry option, so it
    # cannot be declared in the flow above. Setting it by hand would also
    # not survive the entity registry being rebuilt, and this repo does not
    # configure Home Assistant by hand. Hence an automation that puts it
    # back whenever it is 0.
    #
    # The target is templated rather than listing all five, because it has
    # to hold while a charger is missing: `expand` drops an entity that does
    # not exist yet, and the state filter drops one that is unavailable or
    # already set, which leaves the action a no-op instead of an error.
    config.automation = [
      {
        id = "anker_charger_status_interval";
        alias = "Anker chargers: keep the MQTT status requests scheduled";
        mode = "single";
        triggers = [
          # Each interval as it appears (a new entity arrives at 0) or is
          # reset, which covers the integration reloading and a charger
          # coming back.
          {
            trigger = "state";
            entity_id = intervalEntities;
            to = "0";
          }
          # The net: a charger whose entity turned up while Home Assistant
          # was down, or any 0 the state trigger missed.
          {
            trigger = "time_pattern";
            minutes = "/15";
          }
        ];
        actions = [
          {
            action = "number.set_value";
            target.entity_id = "{{ expand(${builtins.toJSON intervalEntities}) | selectattr('state', 'eq', '0') | map(attribute='entity_id') | list }}";
            data.value = statusInterval;
          }
        ];
      }
    ];
  };

  services.home-assistant-reconciler = {
    secrets = {
      anker-email = config.sops.secrets."home-assistant/anker/email".path;
      anker-password = config.sops.secrets."home-assistant/anker/password".path;
    };

    integrations.anker_solix.steps = {
      user = {
        username._secret = "anker-email";
        password._secret = "anker-password";
        country_code = config.services.home-assistant.config.homeassistant.country;
        # The integration's own disclaimer: an unofficial client of an
        # undocumented cloud API, accepted by configuring it at all.
        accept_terms = true;
      };

      # The flow's second step. Its two sections take the integration's
      # defaults for everything not named here: a 60 second poll, device
      # details every tenth poll, and the cloud MQTT stream that carries the
      # chargers' live per-port readings.
      user_options = {
        api_options.scan_interval = 60;
        mqtt_options.mqtt_usage = true;

        # Anker's solar and power-station categories, none of which is on
        # this account, and the USB port settings -- nine control entities
        # per port (timer, schedule, weekdays, remarks), about 45 per
        # charger, where here the ports are read and not scheduled. The port
        # power switches are not part of that category and remain.
        #
        # charger_energy is deliberately absent, though the integration
        # excludes it by default: per-charger energy is most of the reason
        # for putting the rack on a dashboard.
        #
        # powerbank excludes the account's 26K Prime Power Bank (A110A),
        # which is Bluetooth-only: it is bound to the account but never
        # reaches Anker's cloud, so it would be a device that is always
        # unavailable.
        exclude = [
          "powerbank"
          "solar_energy"
          "solarbank_energy"
          "solarbank_pps_energy"
          "smartmeter_energy"
          "smartplug_energy"
          "pps_energy"
          "powerpanel_energy"
          "hes_energy"
          "charger_usb_settings"
        ];
      };
    };

    # Named and placed by serial. Entity IDs are not declared one by one:
    # each charger carries a dozen diagnostic entities plus, once the status
    # requests above are running, its per-port readings. They keep the IDs
    # Home Assistant generated when the integration created them, from the
    # name the charger had in the Anker app at the time, since a rename by a
    # user does not rebuild an entity ID.
    devices = lib.mapAttrsToList (serial: charger: {
      identifier = [
        "anker_solix"
        serial
      ];
      inherit (charger) name area;
    }) chargers;
  };

  sops.secrets = {
    "home-assistant/anker/email" = {
      sopsFile = ../../../../../modules/secrets/home-automation/home-assistant.yaml;
      restartUnits = reconciler;
    };

    "home-assistant/anker/password" = {
      sopsFile = ../../../../../modules/secrets/home-automation/home-assistant.yaml;
      restartUnits = reconciler;
    };
  };
}
