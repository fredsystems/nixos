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

  # How often each charger is asked to publish its status, in seconds
  # (0 to 300, in steps of 5). Nothing else makes the per-port readings
  # exist: see the automation below. 30 against a 60 second Api poll, which
  # is twice the resolution for what the rack draws at no great cost -- one
  # MQTT request per charger per half minute.
  statusInterval = 30;

  # The five chargers and the entity IDs derived from each, stated once in
  # ./chargers.nix because ../energy.nix and ../dashboard/energy.nix read the
  # same table. Three of them run the infrastructure rack; two are household.
  chargers = import ./chargers.nix lib;

  rack = lib.filterAttrs (_: c: c.role == "infrastructure") chargers;

  intervalEntities = lib.mapAttrsToList (_: c: c.interval) chargers;
in
{
  services.home-assistant = {
    customComponents = [
      (config.services.home-assistant.unstablePkgs.callPackage ./package.nix { })
    ];

    config = {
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
      # EVERY RESTART SHOWS THESE ENTITIES UNAVAILABLE FOR TWO TO THREE MINUTES
      #
      # Expected, and it clears itself; do not go looking for a fault. The
      # integration creates an entity only at platform setup, and only for a
      # value it already holds, but the data those entities come from arrives
      # after setup: the interval is restored while the platforms are being
      # set up, a status reply follows within the interval, and the
      # coordinator only notices it has more MQTT values than entities on its
      # next poll, when it reloads the platforms and the readings reappear.
      # Until then the registry holds entities that nothing provides, which
      # Home Assistant reports as unavailable. Measured at 2m30s on
      # 2027-01-01, of which the 60 second Api poll is the larger part.
      #
      # Not worth shortening: pressing the status request at startup would
      # save part of one interval, and halving scan_interval would save
      # another 30 seconds at the price of twice the Api traffic for good.
      #
      # The target is templated rather than listing all five, because it has
      # to hold while a charger is missing: `expand` drops an entity that does
      # not exist yet, and the state filter drops one that is unavailable or
      # already set, which leaves the action a no-op instead of an error.
      automation = [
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

      # A charger's watts, but only while they are a reading rather than a
      # leftover. The integration never ages out an MQTT value: a dropped
      # session is logged and nothing more, the cached values are cleared
      # only when the session is stopped outright, and the port sensors carry
      # no freshness gate of their own. So the power sensor keeps reporting
      # the last watts it saw for as long as the stream is gone, while the
      # Api keeps polling and the device stays otherwise available.
      #
      # Integrating that is what does the damage -- the sum would climb at
      # the last reading's rate for the whole outage and overstate the total
      # by that much -- so the integral takes this gated copy instead, and
      # stops when it goes unavailable. Hidden through the reconciler below,
      # since it is the same watts as the charger's own sensor and exists
      # only to be integrated.
      #
      # Five minutes: a status arrives every `statusInterval`, reported to
      # Home Assistant on a poll at most 60 seconds later, so five minutes is
      # several missed cycles rather than a single late one, and it caps what
      # a silent outage can add at five minutes of the last reading.
      template = [
        {
          sensor = lib.mapAttrsToList (serial: charger: {
            name = "${charger.name} Power";
            unique_id = "anker_solix_${lib.toLower serial}_fresh_power";
            state = "{{ states('${charger.power}') }}";
            availability = ''
              {{ has_value('${charger.power}') and has_value('${charger.mqttTime}')
                 and (now() - as_datetime(states('${charger.mqttTime}'))).total_seconds() < 300 }}'';
            unit_of_measurement = "W";
            device_class = "power";
            state_class = "measurement";
          }) chargers;
        }
      ];

      # The chargers count no energy of their own, and Anker's cloud reports
      # none for a charger that is not part of a power system, so every kWh
      # here is integrated from the watts above. Left-hand Riemann sum: the
      # power reading is a sample that holds until the next status, not a
      # ramp towards it, so taking the interval at its starting value is what
      # the 30 second samples actually mean (trapezoidal would invent a slope
      # between them).
      #
      # max_sub_interval keeps the sum moving while a charger draws a steady
      # load: without it the source can go an hour without a state change,
      # and the integral would sit still and then jump. It does not integrate
      # an unavailable source, which is what makes the gate above work.
      sensor = lib.mapAttrsToList (serial: charger: {
        platform = "integration";
        name = "${charger.name} Energy";
        unique_id = "anker_solix_${lib.toLower serial}_energy";
        source = charger.freshPower;
        method = "left";
        unit_prefix = "k";
        round = 3;
        max_sub_interval = "00:05:00";
      }) chargers;
    };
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
    # requests above are running, its per-port readings. Each keeps the ID
    # Home Assistant generated when the integration registered it, built from
    # whatever the charger was called at that moment, since a rename by a
    # user does not rebuild an entity ID -- so the shape depends on when the
    # entity first had a value, and differs between entities of one charger.
    devices = lib.mapAttrsToList (serial: charger: {
      identifier = [
        "anker_solix"
        serial
      ];
      inherit (charger) name area;
    }) chargers;

    # THE RACK'S PORT SWITCHES ARE NOT A CONTROL ANYONE SHOULD HAVE HERE
    #
    # Each charger carries a switch per port that cuts USB-C power to
    # whatever is plugged into it. On the three rack chargers that is the
    # servers and radios themselves, so the switches are disabled: an
    # automation with a wrong entity_id, a mis-tap on a dashboard or a voice
    # assistant that resolves "turn off the radios" to the wrong thing must
    # not be able to drop power to the infrastructure. Cutting power stays
    # possible where it belongs -- the knob on the charger, or the Anker app.
    #
    # The two household chargers keep theirs: switching a bedside charger off
    # from Home Assistant is a reasonable thing to want.
    #
    # By unique ID rather than entity ID: these were created by a platform
    # reload after the devices had been renamed, so their entity IDs carry
    # area and name both, while the unique IDs are the serial and the port.
    disableEntities = lib.mapAttrsToList (_: charger: {
      platform = "anker_solix";
      uniqueId = charger.portSwitches;
    }) rack;

    entities =
      # The gated copies of the port totals above: the same watts as each
      # charger's own sensor, kept only to be integrated.
      lib.mapAttrsToList (_: charger: {
        entityId = charger.freshPower;
        hidden = true;
      }) chargers
      # The timestamps those gates read, declared with nothing to change so
      # that a run warns when one of them is not registered. Their IDs are
      # the one thing in ./chargers.nix read off the entity registry rather
      # than derived, because the integration's happen to be in two shapes
      # (see the note there) -- and a wrong one is otherwise silent: the gate
      # would simply hold that charger's energy at zero for good.
      ++ lib.mapAttrsToList (_: charger: { entityId = charger.mqttTime; }) chargers;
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
