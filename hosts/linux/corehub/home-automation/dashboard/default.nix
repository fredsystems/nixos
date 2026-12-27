# The Home dashboard (owner, 2026-11-28; it replaced the House dashboard of
# Plan 06, 6.13). A YAML dashboard from the store, so it is declared here and
# read-only in the UI; try layouts in a dashboard made in the UI, then bring
# them here.
#
# A sections view, so one layout serves a phone (one column) up to a desktop
# or a wall tablet (four). Mushroom for the status chips and room tiles,
# Bubble Card for the room pop-ups: a tile opens its room's pop-up at
# #<area id>.
#
# Rooms, and what each room's pop-up holds, come from the reconciler's
# declarations (./devices.nix, ./cameras.nix), so a new Z-Wave load or camera
# shows up in its room without an edit here. `extras` adds the rest by hand.
# The default Overview dashboard is left as Home Assistant makes it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  hass = config.services.home-assistant;
  reconciler = config.services.home-assistant-reconciler;

  areaId = name: lib.toLower (lib.replaceStrings [ " " ] [ "_" ] name);

  # Each room's temperature, where it has a sensor (./climate.nix).
  temperatures = {
    "Living Room" = "sensor.main_floor_temperature";
    "Master Bedroom" = "sensor.master_bedroom_temperature";
    "Office" = "sensor.office_temperature";
    "Server Room" = "sensor.server_room_temperature";
  };

  bubble = attrs: { type = "custom:bubble-card"; } // attrs;

  # FIXME(advanced-camera-card-frigate-media-dir): WORKAROUND, not a fix.
  # The card builds a review thumbnail's URL from Frigate's thumb_path by
  # stripping a leading /media/frigate/, Frigate's default media directory.
  # nvrhub's Frigate (NixOS) keeps its media in /var/lib/frigate, so nothing
  # is stripped and every thumbnail 404s through the Frigate integration's
  # proxy. Strip that prefix too. --replace-fail, so a change upstream
  # fails the build rather than silently dropping the patch.
  #
  # The patched chunk keeps its upstream file name, and Home Assistant serves
  # /local with a 31-day max-age, so browsers kept the unpatched one, the
  # desktop's even through a hard refresh, the chunk being a dynamic import.
  # So the
  # card is served from a directory named for the patch, and every file of
  # it gets a URL no browser has cached. Delete this,
  # and use the package as is, once the card handles any media directory;
  # tracked in .github/tracked-upstream-fixes.json and
  # .github/workflows/track-upstream-fixes.yaml.
  advancedCameraCard =
    let
      patch = ''
        for f in $out/engine-frigate-*.js; do
          substituteInPlace "$f" --replace-fail \
            'replace(/^\/media\/frigate\//,``)' \
            'replace(/^\/(media\/frigate|var\/lib\/frigate)\//,``)'
        done
      '';
    in
    hass.unstablePkgs.home-assistant-custom-lovelace-modules.advanced-camera-card.overrideAttrs
      (old: rec {
        dir = "advanced-camera-card-${old.version}-patched-${
          builtins.substring 0 8 (builtins.hashString "sha256" patch)
        }";
        postInstall =
          (old.postInstall or "")
          + patch
          + ''
            mkdir "$TMPDIR/card"
            mv "$out"/* "$TMPDIR/card/"
            mv "$TMPDIR/card" "$out/${dir}"
          '';
        passthru = (old.passthru or { }) // {
          entrypoint = "${dir}/advanced-camera-card.js";
        };
      });

  button =
    buttonType: entity:
    bubble {
      card_type = "button";
      button_type = buttonType;
      inherit entity;
    };

  # Every deadbolt, from ../devices.nix.
  lockIds = lib.concatMap (
    d: map (e: e.entityId) (lib.filter (e: e.domain == "lock") d.entities)
  ) reconciler.devices;

  # Never a toggle here: a stray tap must not start the disposal or unlock
  # a door.
  stateOnly = [
    "switch.garbage_disposal"
  ]
  ++ lockIds;

  # A Z-Wave load's card: dimmers and fans as sliders, the rest as switches.
  # A switch wrapped as a light is hidden; its light is in reconciler.entities.
  zwaveControls =
    area:
    lib.concatMap (
      d:
      lib.optionals (lib.head d.identifier == "zwave_js" && d.area == area) (
        map (
          e:
          if lib.elem e.entityId stateOnly then
            button "state" e.entityId
          else if e.domain == "light" || e.domain == "fan" then
            button "slider" e.entityId
          else
            button "switch" e.entityId
        ) (lib.filter (e: e.hidden != true) d.entities)
      )
    ) reconciler.devices;

  wrappedLights =
    area:
    map (e: button "switch" e.entityId) (
      lib.filter (e: e.area == area && lib.hasPrefix "light." e.entityId) reconciler.entities
    );

  # Frigate's cameras in the room, as camera.<Frigate name>.
  cameras =
    area:
    map (
      d:
      let
        name = lib.last (lib.splitString ":" (lib.last d.identifier));
      in
      {
        type = "picture-entity";
        entity = "camera.${name}";
        camera_view = "auto";
        aspect_ratio = "16:9";
        show_state = false;
      }
    ) (lib.filter (d: lib.head d.identifier == "frigate" && d.area == area) reconciler.devices);

  extras = {
    "Living Room" = [
      (bubble {
        card_type = "climate";
        entity = "climate.main_floor";
      })
      (bubble {
        card_type = "media-player";
        entity = "media_player.apple_tv";
      })
      (bubble {
        card_type = "media-player";
        entity = "media_player.living_room_homepod";
      })
    ];
    "Front Porch" = [
      (button "switch" "light.front_door_floodlight")
      (button "state" "sensor.doorbell_last_rang" // { name = "Doorbell last rang"; })
    ];
    "Garage" = [
      (bubble {
        card_type = "cover";
        entity = "cover.garage_door";
      })
    ];
    "Office" = [ (button "state" "sensor.printer_toner" // { name = "Printer toner"; }) ];
    "Entrance Hallway" = map (e: button "state" e) [
      "sensor.litter_box_status"
      # Debounced, like the chip above and the reminder automation: the
      # device's own bit reads empty for a few tenths of a second at a time.
      "binary_sensor.litter_box_full_debounced"
      "binary_sensor.litter_box_drawer_out"
      "sensor.litter_box_visits_today"
      "sensor.litter_box_time_today"
      "sensor.litter_box_cat_weight"
    ];
  };

  popUp =
    area:
    bubble {
      card_type = "pop-up";
      hash = "#${areaId area}";
      name = area;
      icon = reconciler.areaIcons.${area} or "mdi:floor-plan";
      cards =
        lib.optional (temperatures ? ${area}) (
          button "state" temperatures.${area} // { name = "Temperature"; }
        )
        ++ zwaveControls area
        ++ wrappedLights area
        ++ extras.${area} or [ ]
        ++ cameras area;
    };

  # A room's tile: its icon, lit when anything in it is on, its temperature
  # and how many lights and fans are on. Opens its pop-up. The area by its
  # name, which area_entities takes too: the registry's ID need not be the
  # slug of the name (only the pop-up's #hash is ours to choose).
  roomTile =
    area:
    let
      temperature = temperatures.${area} or null;
      on = "area_entities('${area}') | select('match', '(light|fan)\\.') | select('is_state', 'on') | list | count";
    in
    {
      type = "custom:mushroom-template-card";
      primary = area;
      icon = reconciler.areaIcons.${area} or "mdi:floor-plan";
      color = "{{ 'amber' if (${on}) > 0 else 'disabled' }}";
      secondary =
        lib.optionalString (temperature != null)
          "{{ (states('${temperature}') | float(0) | round(1) ~ '° · ') if has_value('${temperature}') else '' }}"
        + "{% set n = ${on} %}{{ (n ~ ' on') if n > 0 else 'All off' }}";
      tap_action = {
        action = "navigate";
        navigation_path = "#${areaId area}";
      };
    };

  # Half the width each, so the two floors sit side by side; a phone stacks
  # them.
  floorSection = name: floor: {
    type = "grid";
    column_span = 2;
    cards = [
      {
        type = "heading";
        heading = name;
        inherit (floor) icon;
      }
    ]
    ++ map roomTile floor.areas;
  };

  script = name: label: icon: {
    type = "custom:mushroom-template-card";
    entity = "script.${name}";
    primary = label;
    inherit icon;
    color = "indigo";
    # Asks first: a stray tap on Good Morning disarms the house.
    tap_action = {
      action = "perform-action";
      perform_action = "script.${name}";
      confirmation.text = "Run ${label}?";
    };
  };

  chip =
    type: entity: attrs:
    { inherit type entity; } // attrs;

  # Every camera, full width under the rooms, as many to a row as the width
  # suits: two on a phone, three in a window up to 1920px, four on a wider
  # screen (at full width on a 4K desktop three made each so large the last
  # row was off screen). A section cannot change its column count with the
  # width, so it holds a grid per range and shows the one that fits.
  cameraGrids =
    map
      (
        { columns, query }:
        {
          type = "grid";
          inherit columns;
          square = false;
          cards = lib.concatMap cameras rooms;
          grid_options.columns = "full";
          visibility = [
            {
              condition = "screen";
              media_query = query;
            }
          ];
        }
      )
      [
        {
          columns = 2;
          query = "(width < 768px)";
        }
        {
          columns = 3;
          query = "(768px <= width < 1920px)";
        }
        {
          columns = 4;
          query = "(width >= 1920px)";
        }
      ];

  # Downstairs first, then upstairs.
  floors = lib.sort (a: b: a.value.level < b.value.level) (lib.attrsToList reconciler.floors);
  rooms = lib.concatMap (f: f.value.areas) floors;

  toSecurity = {
    action = "navigate";
    navigation_path = "/house-mode/security";
  };

  security = import ./security.nix {
    inherit
      lib
      reconciler
      cameras
      rooms
      ;
  };

  views = [
    homeView
    security.view
    (import ./climate.nix { inherit lib temperatures; }).view
    (import ./energy.nix).view
    (import ./aviation.nix).view
    (import ./systems.nix).view
  ];

  dashboard = (pkgs.formats.yaml { }).generate "home-dashboard.yaml" {
    title = "Home";
    inherit views;
  };

  homeView = {
    title = "Home";
    path = "home";
    type = "sections";
    max_columns = 4;
    sections = [
      {
        type = "grid";
        column_span = 4;
        cards = [
          {
            type = "custom:mushroom-chips-card";
            chips = [
              (chip "entity" "input_select.house_mode" { icon = "mdi:home-account"; })
              (chip "entity" "person.fred" { use_entity_picture = true; })
              (chip "alarm-control-panel" "alarm_control_panel.alarm_panel" {
                tap_action = toSecurity;
                hold_action = toSecurity;
                double_tap_action = toSecurity;
              })
            ]
            ++ map (id: chip "entity" id { }) lockIds
            ++ [
              (chip "entity" "cover.garage_door" { })
              (chip "weather" "weather.main_floor" {
                show_conditions = true;
                show_temperature = true;
              })
              (chip "entity" "sensor.sense_6241_energy" { icon = "mdi:flash"; })
              # The litter box (../tuya.nix): today's visits, red when full,
              # blue while cleaning; opens the Entrance Hallway pop-up.
              {
                type = "template";
                icon = "mdi:cat";
                content = "{{ states('sensor.litter_box_visits_today') }} today";
                # The debounced sensor, not the device's own: the raw
                # full_fault bit glitches off for a few tenths of a second at
                # a time (../tuya.nix), which flickered the chip.
                icon_color = "{{ 'red' if is_state('binary_sensor.litter_box_full_debounced', 'on') else ('blue' if is_state('sensor.litter_box_status', 'cleaning') else 'grey') }}";
                tap_action = {
                  action = "navigate";
                  navigation_path = "#entrance_hallway";
                };
              }
              # Only while a fleet alert fires (../fleet-alerts.nix).
              {
                type = "conditional";
                conditions = [
                  {
                    condition = "numeric_state";
                    entity = "sensor.firing_alerts";
                    above = 0;
                  }
                ];
                chip = chip "entity" "sensor.firing_alerts" {
                  icon = "mdi:alert-circle";
                  icon_color = "red";
                  tap_action = {
                    action = "navigate";
                    navigation_path = "/house-mode/systems";
                  };
                };
              }
              {
                type = "conditional";
                conditions = [
                  {
                    condition = "state";
                    entity = "timer.house_awake_expiry";
                    state = "active";
                  }
                ];
                chip = chip "entity" "timer.house_awake_expiry" { icon = "mdi:timer-sand"; };
              }
            ];
          }
          (script "good_night" "Good Night" "mdi:weather-night")
          (script "good_morning" "Good Morning" "mdi:weather-sunny")
        ];
      }
    ]
    ++ map (f: floorSection f.name f.value) floors
    ++ [
      {
        type = "grid";
        column_span = 4;
        cards = [
          {
            type = "heading";
            heading = "Cameras";
            icon = "mdi:cctv";
          }
        ]
        ++ cameraGrids;
      }
      # The pop-ups, hidden until a room tile opens one.
      {
        type = "grid";
        cards = map popUp rooms;
      }
    ];
  };
in
{
  services.home-assistant = {
    customLovelaceModules = with hass.unstablePkgs.home-assistant-custom-lovelace-modules; [
      mushroom
      bubble-card
      advancedCameraCard
      auto-entities
      mini-graph-card
    ];

    config.lovelace.dashboards.house-mode = {
      mode = "yaml";
      title = "Home";
      icon = "mdi:home";
      show_in_sidebar = true;
      filename = toString dashboard;
    };
  };

  assertions = [
    {
      assertion = !(lib.any security.offersAway (security.alarmCards views));
      message = ''
        corehub: a dashboard alarm card or chip can arm AWAY, by listing it in
        `states` (or leaving `states` unset) or by opening Home Assistant's
        alarm dialog (an action left as more-info). The house is armed STAY
        only; see ./house-mode.nix.
      '';
    }
  ];
}
