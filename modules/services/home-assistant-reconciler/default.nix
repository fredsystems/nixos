# Declarative onboarding, integrations, areas, devices and entities for Home
# Assistant.
#
# configuration.yaml covers automations, scripts, helpers and dashboards, but
# Home Assistant keeps the rest in .storage: the owner account, config entries
# for UI-only integrations (mqtt, zwave_js, frigate, ...), the area registry,
# and the device and entity registries that decide entity IDs. Hand-editing
# .storage is not an option, because the schema is internal and Home Assistant
# rewrites those files while it runs.
#
# This module runs ./reconcile.py after Home Assistant starts. It applies the
# tables below through the same REST and websocket APIs the frontend uses, and
# changes nothing when they already hold. See
# agent-docs/plans/PLAN_06_HOME_ASSISTANT.md, "Home Assistant's configuration
# is declarative".
#
# What it owns, and what it leaves alone:
#
#   onboarding     completed once, creating the owner from `owner`.
#   integrations   one config entry per declared integration. A declared
#                  domain is owned outright: other entries of it are removed.
#                  Changing an integration's steps removes and recreates its
#                  entry; changing only its options reruns the options flow.
#                  With pruneIntegrations, entries of undeclared domains are
#                  removed too, except keepDomains.
#   areas          created from `areas`; with pruneAreas, others are removed.
#   floors         likewise, each with its areas; with pruneFloors, others
#                  are removed.
#   devices        only the declared ones are touched, and only the fields
#                  that are not null.
#   entities       likewise, for entities found by entity ID, such as ones
#                  with no device.
#
# It logs in as the owner on every run and revokes that session at the end, so
# no long-lived token exists. The password therefore has to keep matching the
# account; change it in sops and in the UI together.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.home-assistant-reconciler;
  hass = config.services.home-assistant;
  declaredDomains = lib.mapAttrsToList (_: i: i.domain) cfg.integrations;

  # Whether the timer's light pass has anything to do.
  lightPass = cfg.ignoreDiscoveries != [ ] || cfg.disableEntities != [ ];

  # The full run's and the light pass's, which log in the same way.
  sandbox = {
    User = "hass";
    Group = "hass";
    LoadCredential = [
      "owner-password:${cfg.owner.passwordFile}"
    ]
    ++ lib.mapAttrsToList (name: path: "${name}:${path}") cfg.secrets;

    NoNewPrivileges = true;
    PrivateTmp = true;
    ProtectSystem = "strict";
    ProtectHome = true;
    ReadWritePaths = [ hass.configDir ];
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
    ];
  };

  json = pkgs.formats.json { };

  entityModule = {
    options = {
      domain = lib.mkOption {
        type = lib.types.str;
        example = "light";
        description = "Entity domain, the part of the entity ID before the dot.";
      };

      originalName = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Pick the entity whose integration-given name is this, when the
          device has several in `domain`. Without this or `uniqueId`, the one
          entity in `domain` that is not a config or diagnostic entity is used.
        '';
      };

      uniqueId = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Pick the entity with this registry unique ID.";
      };

      entityId = lib.mkOption {
        type = lib.types.strMatching "[a-z_]+\\.[a-z0-9_]+";
        example = "light.kitchen";
        description = "Entity ID to give it. Automations refer to this.";
      };

      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Display name. Null leaves the name alone.";
      };

      nameFromDevice = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Show the entity under its device's name: clears a name given to the
          entity itself, which Home Assistant would otherwise put after the
          device's ("Office Fan Office Fan"). Not together with `name`.
        '';
      };

      icon = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "mdi:ceiling-fan";
        description = "Icon, overriding the integration's. Null leaves it alone.";
      };

      hidden = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Hide it from the UI's default views, e.g. a switch that is also
          wrapped as a light. Null leaves it alone. Only hiding by the user is
          changed; an integration's own hiding is never undone.
        '';
      };

      unitOfMeasurement = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "°C";
        description = ''
          A sensor's display unit, as set in its settings dialog, overriding
          the unit system's. Sensors only. Null leaves it alone.
        '';
      };

      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Enable the entity although its integration disables it by default,
          as with a config select an automation needs. False leaves an
          integration's disabling as it is.
        '';
      };
    };
  };

  # An entity found by its entity ID rather than through a device: one that
  # has no device, such as a `switch` light platform wrapper from
  # configuration.yaml.
  standaloneEntityModule = {
    options = {
      entityId = lib.mkOption {
        type = lib.types.strMatching "[a-z_]+\\.[a-z0-9_]+";
        example = "light.stair_light";
        description = "The entity's current ID.";
      };

      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Display name. Null leaves the name alone.";
      };

      area = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Name of a declared area. Null leaves the area alone.";
      };

      nameFromDevice = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Show the entity under its device's name: clears a name given to the
          entity itself, which Home Assistant would otherwise put after the
          device's ("Office Fan Office Fan"). Not together with `name`.
        '';
      };

      icon = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "mdi:ceiling-fan";
        description = "Icon, overriding the integration's. Null leaves it alone.";
      };

      hidden = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = ''
          Hide it from the UI's default views, e.g. a switch that is also
          wrapped as a light. Null leaves it alone. Only hiding by the user is
          changed; an integration's own hiding is never undone.
        '';
      };
    };
  };

  deviceModule = {
    options = {
      identifier = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        example = [
          "zwave_js"
          "3579141642-16"
        ];
        description = ''
          One of the device's registry identifiers, as `[ domain id ]`. For
          Z-Wave JS this is `[ "zwave_js" "<home id in decimal>-<node id>" ]`.
          `{entry:<name>}` is replaced by the config entry ID of the declared
          integration `<name>`, for integrations whose identifiers contain
          it, such as Frigate's `[ "frigate" "{entry:frigate}:<camera>" ]`.
        '';
      };

      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Device name. Null leaves the name alone.";
      };

      area = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Name of a declared area. Null leaves the area alone.";
      };

      entities = lib.mkOption {
        type = lib.types.listOf (lib.types.submodule entityModule);
        default = [ ];
        description = "The device's entities to name.";
      };

      keepEntities = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        description = ''
          Entity IDs to keep enabled on this device. Every other entity on it
          is disabled, which takes it out of the UI and the recorder, and a
          kept one disabled here earlier is enabled again. Entities the
          integration disables itself are left alone, unless declared with
          `enable`. Null touches nothing.
        '';
      };
    };
  };

  floorModule = {
    options = {
      level = lib.mkOption {
        type = lib.types.nullOr lib.types.int;
        default = null;
        example = 1;
        description = "Floor level, 0 for the ground floor. Orders the floors in the UI.";
      };

      icon = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "mdi:home-floor-1";
        description = "Icon. Null leaves it alone.";
      };

      areas = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Names of declared areas on this floor.";
      };
    };
  };

  integrationModule =
    { name, ... }:
    {
      options = {
        domain = lib.mkOption {
          type = lib.types.str;
          default = name;
          defaultText = lib.literalExpression "<name>";
          description = "Integration domain, e.g. `mqtt` or `zwave_js`.";
        };

        steps = lib.mkOption {
          type = lib.types.attrsOf json.type;
          default = { };
          description = ''
            Answers to the integration's config flow, keyed by step ID. A form
            step takes an attrset of field values; a menu step takes the ID of
            the option to choose. `{ _secret = "<name>"; }` anywhere in a value
            is replaced by the credential of that name from `secrets`.

            A step that is not declared fails the run with the fields it asks
            for, which is how to find out what a flow needs.
          '';
        };

        optionsFlow = lib.mkOption {
          type = lib.types.attrsOf json.type;
          default = { };
          description = "Answers to the integration's options flow, like `steps`.";
        };
      };
    };

  declaration = json.generate "home-assistant-reconciler.json" {
    # Where Home Assistant may be answering: `port`, and the declared
    # http.server_port while it is being moved there.
    urls = map (p: "http://127.0.0.1:${toString p}") (
      lib.unique ([ cfg.port ] ++ lib.optional (cfg.http ? server_port) cfg.http.server_port)
    );
    stateFile = "${hass.configDir}/.nix-reconciler-state.json";
    inherit (cfg)
      startTimeout
      deviceTimeout
      areas
      areaIcons
      floors
      pruneAreas
      pruneFloors
      pruneIntegrations
      keepDomains
      ignoreDiscoveries
      backup
      energy
      http
      ;
    persons = lib.mapAttrs (_: p: { inherit (p) deviceTrackers; }) cfg.persons;
    disableEntities = map (r: { inherit (r) platform uniqueId; }) cfg.disableEntities;
    inherit (cfg) afterRename;
    owner = {
      inherit (cfg.owner) name username language;
      password._secret = "owner-password";
    };
    integrations = lib.mapAttrs (_: i: {
      inherit (i) domain steps;
      options = i.optionsFlow;
    }) cfg.integrations;
    devices = map (d: {
      inherit (d)
        identifier
        name
        area
        keepEntities
        ;
      entities = map (e: {
        inherit (e)
          domain
          originalName
          uniqueId
          entityId
          name
          nameFromDevice
          icon
          hidden
          unitOfMeasurement
          enable
          ;
      }) d.entities;
    }) cfg.devices;
    entities = map (e: {
      inherit (e)
        entityId
        name
        nameFromDevice
        area
        icon
        hidden
        ;
    }) cfg.entities;
  };

  reconcile = pkgs.writers.writePython3Bin "home-assistant-reconcile" {
    libraries = [ pkgs.python3Packages.aiohttp ];
    flakeIgnore = [
      "E501"
      "W503"
    ];
  } (builtins.readFile ./reconcile.py);
in
{
  options.services.home-assistant-reconciler = {
    enable = lib.mkEnableOption "applying declared onboarding, integrations and registry entries to Home Assistant";

    owner = {
      name = lib.mkOption {
        type = lib.types.str;
        description = "The owner's display name.";
      };

      username = lib.mkOption {
        type = lib.types.str;
        description = "The owner's login name.";
      };

      passwordFile = lib.mkOption {
        type = lib.types.path;
        description = ''
          File holding the owner's password, e.g. a sops secret. Read through
          LoadCredential, so it may be root-only. Used to create the owner at
          onboarding and to log in on every later run.
        '';
      };

      language = lib.mkOption {
        type = lib.types.str;
        default = "en";
        description = "The owner's language.";
      };
    };

    secrets = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      example = lib.literalExpression ''{ mqtt-password = config.sops.secrets."mqtt".path; }'';
      description = ''
        Files referenced from integration steps as `{ _secret = "<name>"; }`.
        Read through LoadCredential, so they may be root-only.
      '';
    };

    integrations = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule integrationModule);
      default = { };
      description = "Integrations to configure, one config entry each.";
    };

    pruneIntegrations = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Remove config entries of domains that are neither declared nor in
        `keepDomains`.
      '';
    };

    keepDomains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Domains whose entries are never pruned, in addition to `mobile_app`,
        which the reconciler always keeps: the companion app creates those
        entries when a phone registers, so they cannot be declared. Kept out
        of this option's default because setting the option replaces its
        default, which once dropped `mobile_app` and pruned both phones.
      '';
    };

    ignoreDiscoveries = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "ipp" ];
      description = ''
        Domains whose discovered devices are marked ignored, as the
        frontend's Ignore button does, so they are neither set up nor
        offered again. Done on every run, and every `lightInterval` by the
        light pass, since a device is discovered whenever it shows up on the
        network rather than when a run happens. The domain's integration must
        be installed (`extraComponents`) for Home Assistant to discover it
        at all; without it, each discovery logs an error instead.
      '';
    };

    lightInterval = lib.mkOption {
      type = lib.types.str;
      default = "15min";
      description = ''
        How often the light pass runs (systemd time span): the pass that
        applies `ignoreDiscoveries` and `disableEntities`, both of which
        answer to what has appeared since the last run.
      '';
    };

    areas = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Area names.";
    };

    areaIcons = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "Living Room" = "mdi:sofa";
      };
      description = ''
        Icons of declared areas, by name. An area not listed keeps whatever
        icon it has.
      '';
    };

    pruneAreas = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Remove areas that are not declared, such as onboarding's defaults.";
    };

    floors = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule floorModule);
      default = { };
      example = lib.literalExpression ''{ Upstairs = { level = 1; areas = [ "Office" ]; }; }'';
      description = "Floors by name, and the areas on each.";
    };

    pruneFloors = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Remove floors that are not declared.";
    };

    devices = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule deviceModule);
      default = [ ];
      description = "Devices to name and place, and their entities.";
    };

    entities = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule standaloneEntityModule);
      default = [ ];
      description = ''
        Entities to name, place or hide by entity ID, for those not reached
        through `devices`. One that is not registered is skipped with a
        warning.
      '';
    };

    afterRename = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[a-z0-9_]+\\.[a-z0-9_]+");
      default = [ ];
      example = [ "homekit.reload" ];
      description = ''
        Services, without data, called once at the end of a run that renamed
        an entity. For integrations that read entity IDs only when they
        start: a device added in the same deploy is renamed after they have
        started, and they miss it until reloaded.
      '';
    };

    disableEntities = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            platform = lib.mkOption {
              type = lib.types.str;
              description = "Integration whose entities the rule covers, e.g. `sense`.";
            };
            uniqueId = lib.mkOption {
              type = lib.types.str;
              description = "Python regular expression the whole unique ID must match.";
            };
          };
        }
      );
      default = [ ];
      example = lib.literalExpression ''[ { platform = "sense"; uniqueId = "[0-9]+-[^-]+-(weekly|yearly)-energy"; } ]'';
      description = ''
        Entities disabled by pattern, for integrations that keep adding
        entities, where a per-device keepEntities list would always lag. Every
        entity of a listed platform whose unique ID matches one of its rules
        is disabled. One a rule disabled that no longer matches, because the
        rule changed or went, is enabled again; the reconciler records which
        it disabled, so entities disabled by keepEntities, by a person or by
        the integration are never touched.

        Applied on every run, and every `lightInterval` by the light pass,
        since an integration registers an entity when it first has a value
        for it: one fed by MQTT or another late source can appear hours after
        the run that declared the rule, and a rule that disables a switch
        which cuts power to something must not wait for the next deploy. The
        light pass only disables -- re-enabling needs a full run.
      '';
    };

    persons = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options.deviceTrackers = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            description = "Device tracker entity IDs the person follows, exactly.";
          };
        }
      );
      default = { };
      example = lib.literalExpression ''{ Fred.deviceTrackers = [ "device_tracker.iphone" ]; }'';
      description = ''
        Persons by name, and the device trackers each follows; trackers
        not listed are removed from the person. Persons themselves come
        from Home Assistant (the owner's at onboarding); one that does not
        exist is skipped with a warning.
      '';
    };

    backup = lib.mkOption {
      type = lib.types.nullOr json.type;
      default = null;
      description = ''
        Arguments to the `backup/config/update` websocket command, applied
        when the current backup settings differ. Null leaves them alone.
      '';
    };

    energy = lib.mkOption {
      type = lib.types.nullOr json.type;
      default = null;
      example = {
        energy_sources = [
          {
            type = "grid";
            stat_energy_from = "sensor.daily_from_grid";
          }
        ];
        device_consumption = [ ];
      };
      description = ''
        The Energy dashboard's preferences, as the `energy/save_prefs`
        websocket command takes them: `energy_sources`, `device_consumption`.
        Saved when the current ones differ; a declared list replaces Home
        Assistant's. Null leaves them alone.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8123;
      description = ''
        Port Home Assistant serves on, reached on 127.0.0.1. Match it to
        `http.server_port` when that is set.

        To move Home Assistant to another port, change `http.server_port`
        and leave this at the port it serves on now. The reconciler tries
        both, so it applies the change through the old port and confirms it
        on the new one. Then set this to match.
      '';
    };

    http = lib.mkOption {
      type = lib.types.nullOr json.type;
      default = null;
      example = lib.literalExpression ''
        {
          server_host = [ "127.0.0.1" ];
          server_port = 8123;
          use_x_forwarded_for = true;
          trusted_proxies = [ "127.0.0.1/32" ];
        }
      '';
      description = ''
        Home Assistant's HTTP settings, for 2026.11 and later, where they live
        in .storage and `http:` in configuration.yaml is only imported once.
        Applied through `http/config/configure`, which restarts Home
        Assistant, then confirmed once it answers. Write values in the form
        Home Assistant stores them, e.g. networks as `127.0.0.1/32`, or every
        run sees a difference. Null leaves them alone.
      '';
    };

    startTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Seconds to wait for Home Assistant, and for entries to load.";
    };

    deviceTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 120;
      description = ''
        Seconds to wait for declared devices to appear in the registry.
        Devices still missing after that are skipped with a warning, so an
        unplugged switch does not fail a deploy.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = hass.enable;
        message = "services.home-assistant-reconciler needs services.home-assistant.enable.";
      }
      {
        assertion = lib.all (d: !(lib.elem d declaredDomains)) cfg.ignoreDiscoveries;
        message = "services.home-assistant-reconciler: ignoreDiscoveries lists a domain that is declared in integrations.";
      }
      {
        assertion = lib.all (a: lib.elem a cfg.areas) (lib.attrNames cfg.areaIcons);
        message = "services.home-assistant-reconciler: areaIcons names an area that is not in areas.";
      }
    ];

    systemd = {
      services.home-assistant-reconciler = {
        description = "Apply declared Home Assistant configuration";
        after = [ "home-assistant.service" ];
        requires = [ "home-assistant.service" ];
        partOf = [ "home-assistant.service" ];
        # multi-user.target too: a switch then starts it again after a failed
        # run (it stays active after a good one), not only when Home Assistant
        # itself changes.
        wantedBy = [
          "home-assistant.service"
          "multi-user.target"
        ];

        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # Applying the HTTP settings makes Home Assistant restart itself,
          # which (PartOf) stops this run mid-way; the run started with the
          # new Home Assistant confirms them. That stop is expected, so it
          # counts as a clean exit rather than leaving the unit failed.
          SuccessExitStatus = "SIGTERM";
          ExecStart = "${lib.getExe reconcile} ${declaration}";
        }
        // sandbox;
      };

      services.home-assistant-reconciler-light = lib.mkIf lightPass {
        description = "Ignore discovered Home Assistant devices and disable ruled entities";
        # A tick during a Home Assistant restart waits for its API, as the
        # full run does, rather than failing.
        after = [
          "home-assistant.service"
          "home-assistant-reconciler.service"
        ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe reconcile} --light ${declaration}";
        }
        // sandbox;
      };

      timers.home-assistant-reconciler-light = lib.mkIf lightPass {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnActiveSec = cfg.lightInterval;
          OnUnitActiveSec = cfg.lightInterval;
        };
      };
    };
  };
}
