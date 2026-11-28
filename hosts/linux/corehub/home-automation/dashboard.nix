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

  # Never a toggle here: a stray tap must not start the disposal or unlock
  # the door.
  stateOnly = [
    "switch.garbage_disposal"
    "lock.front_door"
  ];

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
  # and how many lights and fans are on. Opens its pop-up.
  roomTile =
    area:
    let
      temperature = temperatures.${area} or null;
      on = "area_entities(area) | select('match', '(light|fan)\\.') | select('is_state', 'on') | list | count";
    in
    {
      type = "custom:mushroom-template-card";
      area = areaId area;
      primary = area;
      icon = reconciler.areaIcons.${area} or "mdi:floor-plan";
      color = "{{ 'amber' if (${on}) > 0 else 'disabled' }}";
      secondary =
        lib.optionalString (temperature != null)
          "{{ (states('${temperature}') | float(0) | round(0) | int ~ '° · ') if has_value('${temperature}') else '' }}"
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
          query = "(max-width: 767px)";
        }
        {
          columns = 3;
          query = "(min-width: 768px) and (max-width: 1919px)";
        }
        {
          columns = 4;
          query = "(min-width: 1920px)";
        }
      ];

  # Downstairs first, then upstairs.
  floors = lib.sort (a: b: a.value.level < b.value.level) (lib.attrsToList reconciler.floors);
  rooms = lib.concatMap (f: f.value.areas) floors;

  toSecurity = {
    action = "navigate";
    navigation_path = "/house-mode/security";
  };

  noAction = {
    action = "none";
  };

  # The alarm, the lock, the garage, the doorbell and the cameras.
  securityView = {
    title = "Security";
    path = "security";
    icon = "mdi:shield-home";
    type = "sections";
    max_columns = 4;
    sections = [
      {
        type = "grid";
        cards = [
          {
            type = "heading";
            heading = "Status";
            icon = "mdi:shield-home";
          }
          # Arm Home (STAY) and Disarm only, never Away: the pets trip the
          # indoor motion sensors (./house-mode.nix). Mushroom offers Away
          # unless `states` says otherwise, and Home Assistant's own alarm
          # dialog always does, so the card never opens it.
          {
            type = "custom:mushroom-alarm-control-panel-card";
            entity = "alarm_control_panel.alarm_panel";
            name = "Alarm";
            states = [ "armed_home" ];
            tap_action = noAction;
            hold_action = noAction;
            double_tap_action = noAction;
          }
          {
            type = "custom:mushroom-lock-card";
            entity = "lock.front_door";
            secondary_info = "last-changed";
          }
          {
            type = "custom:mushroom-cover-card";
            entity = "cover.garage_door";
            show_buttons_control = true;
            secondary_info = "last-changed";
          }
          {
            type = "custom:mushroom-select-card";
            entity = "input_select.house_mode";
            icon = "mdi:home-account";
          }
        ];
      }
      {
        type = "grid";
        column_span = 3;
        cards = [
          {
            type = "heading";
            heading = "Cameras";
            icon = "mdi:cctv";
          }
          # One camera at a time, with Frigate's alerts as thumbnails and a
          # timeline under it; swipe or pick another.
          {
            type = "custom:advanced-camera-card";
            # The doorbell first, then the rest of the way in.
            cameras = map (c: { camera_entity = c.entity; }) (
              lib.concatMap cameras (
                [
                  "Front Porch"
                  "Garage"
                ]
                ++ lib.subtractLists [ "Front Porch" "Garage" ] rooms
              )
            );
            dimensions.aspect_ratio = "16:9";
            live.controls = {
              thumbnails.mode = "below";
              timeline.mode = "below";
            };
            # A menu bar above the video, always shown, rather than one that
            # opens on a tap: playing an alert's clip leaves the live view,
            # and the way back (Live, or the card's own icon) was hidden.
            menu = {
              style = "outside";
              buttons = lib.genAttrs [ "live" "clips" "cameras" "fullscreen" ] (_: {
                enabled = true;
              });
            };
            # And back to live by itself two minutes after the last touch.
            view = {
              interaction_seconds = 120;
              default_reset.after_interaction = true;
            };
            grid_options.columns = "full";
          }
        ];
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          {
            type = "heading";
            heading = "Front porch";
            icon = reconciler.areaIcons."Front Porch";
          }
          {
            type = "custom:mushroom-template-card";
            entity = "binary_sensor.doorbell_visitor";
            primary = "Doorbell";
            icon = "mdi:doorbell-video";
            color = "{{ 'amber' if is_state(entity, 'on') else 'disabled' }}";
            # Not the press sensor's last_changed, which a restart resets
            # (./reolink.nix).
            secondary = "{{ ('Last rang ' ~ relative_time(as_datetime(states('sensor.doorbell_last_rang'))) ~ ' ago') if has_value('sensor.doorbell_last_rang') else 'No ring recorded yet' }}";
            tap_action.action = "more-info";
          }
          {
            type = "custom:mushroom-light-card";
            entity = "light.front_door_floodlight";
            use_light_color = true;
          }
          {
            type = "picture-entity";
            entity = "image.doorbell_person";
            name = "Last person at the door";
            show_state = false;
          }
        ];
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          {
            type = "heading";
            heading = "Activity";
            icon = "mdi:history";
          }
          {
            type = "logbook";
            hours_to_show = 24;
            target.entity_id = [
              "alarm_control_panel.alarm_panel"
              "lock.front_door"
              "cover.garage_door"
              "binary_sensor.doorbell_visitor"
              "input_select.house_mode"
            ];
            grid_options.columns = "full";
          }
        ];
      }
    ];
  };

  # Every alarm card or chip in the dashboard, anywhere it is nested.
  alarmCards =
    let
      walk =
        v:
        if lib.isAttrs v then
          lib.optional (lib.hasPrefix "alarm_control_panel." (v.entity or "")) v
          ++ lib.concatMap walk (lib.attrValues v)
        else if lib.isList v then
          lib.concatMap walk v
        else
          [ ];
    in
    walk views;

  # What an alarm card may not do: offer Away (Mushroom's card offers it
  # unless `states` leaves it out), or open Home Assistant's alarm dialog,
  # which always does (more-info, the default for every action left unset).
  offersAway =
    card:
    (
      card.type == "custom:mushroom-alarm-control-panel-card"
      && lib.elem "armed_away" (card.states or [ "armed_away" ])
    )
    || lib.any (a: ((card.${a} or { }).action or "more-info") == "more-info") [
      "tap_action"
      "hold_action"
      "double_tap_action"
    ];

  views = [
    homeView
    securityView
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
              (chip "entity" "lock.front_door" { })
              (chip "entity" "cover.garage_door" { })
              (chip "weather" "weather.main_floor" {
                show_conditions = true;
                show_temperature = true;
              })
              (chip "entity" "sensor.sense_6241_energy" { icon = "mdi:flash"; })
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
      assertion = !(lib.any offersAway alarmCards);
      message = ''
        corehub: a dashboard alarm card or chip can arm AWAY, by listing it in
        `states` (or leaving `states` unset) or by opening Home Assistant's
        alarm dialog (an action left as more-info). The house is armed STAY
        only; see ./house-mode.nix.
      '';
    }
  ];
}
