# The Security tab of the Home dashboard (./default.nix): the alarm, the
# lock, the garage, the doorbell and the cameras. Also the check that no
# alarm card or chip anywhere in the dashboard can arm AWAY.
{
  lib,
  reconciler,
  cameras,
  rooms,
}:
let
  noAction = {
    action = "none";
  };
in
{
  view = {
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
          # When the owner is back; the return-day mop and the readiness
          # check read it (../vacation.nix).
          {
            type = "entities";
            entities = [ "input_datetime.vacation_return" ];
          }
          # Today's presence simulation (../presence-simulation.nix), which
          # drives the lights only on Vacation.
          {
            type = "markdown";
            title = "Light simulation today";
            content = ''
              {%- set ev = state_attr('sensor.presence_simulation_plan', 'events') or [] -%}
              {%- set most = ev | map(attribute='off') | map('length') | max if ev else 0 -%}
              {%- if not is_state('input_select.house_mode', 'Vacation') %}_Runs only on Vacation._

              {% endif -%}
              {%- for e in ev %}
              - **{{ '%02d:%02d' % (e.m // 60, e.m % 60) }}**
              {%- if e.on %} on: {{ e.on | map('state_attr', 'friendly_name') | join(', ') }}{% endif -%}
              {%- if e.off %} {{ 'everything off' if e.off | length == most else 'off: ' ~ (e.off | map('state_attr', 'friendly_name') | join(', ')) }}{% endif %}
              {%- endfor %}'';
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
    views:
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
}
