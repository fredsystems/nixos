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

  scheduleState = "sensor.vacation_schedule_state";
  startAt = "input_datetime.vacation_start";
  endAt = "input_datetime.vacation_end";

  # Every deadbolt, from ../devices.nix: a lock added there gets a card and a
  # logbook row here without editing this file.
  lockIds = lib.concatMap (
    d: map (e: e.entityId) (lib.filter (e: e.domain == "lock") d.entities)
  ) reconciler.devices;

  # Shown only while the schedule is in (or out of) a given state. A sections
  # view takes `visibility` on the card itself, so this needs no conditional
  # wrapper (which would hold a grid cell of its own even when hidden). The
  # frontend's state condition takes state_not, so the Cancel button is one
  # card for both pending and active rather than two.
  whenIs =
    state: card:
    card
    // {
      visibility = [
        {
          condition = "state";
          entity = scheduleState;
          inherit state;
        }
      ];
    };

  whenIsNot =
    state_not: card:
    card
    // {
      visibility = [
        {
          condition = "state";
          entity = scheduleState;
          inherit state_not;
        }
      ];
    };

  # A card that is only a button: presses an input_button (../vacation.nix).
  pressButton = primary: icon: icon_color: entity: {
    type = "custom:mushroom-template-card";
    inherit primary icon icon_color;
    tap_action = {
      action = "perform-action";
      perform_action = "input_button.press";
      target.entity_id = entity;
    };
  };

  # "now", "in 25 minutes", "in 4 hours", "in 3 days", from a number of
  # seconds. ../vacation.nix says the same thing in its pushes; a dashboard
  # card cannot read that module's templates, so the wording lives in both.
  # The opening tag has no left-trim dash on purpose: this is interpolated
  # mid-sentence, and {%- would eat the space before it.
  soon = secs: ''
    {% if ${secs} < 60 %}now
    {%- elif ${secs} < 5400 %}in {{ (${secs} / 60) | round | int }} minutes
    {%- elif ${secs} < 172800 %}in {{ (${secs} / 3600) | round | int }} hours
    {%- else %}in {{ (${secs} / 86400) | round | int }} days
    {%- endif -%}'';

  # The planner (../vacation.nix). One region with three faces, keyed on
  # sensor.vacation_schedule_state. The pickers are always the live helpers,
  # so there is no draft to add and commit: while idle they hold a proposal
  # that ../vacation.nix keeps fresh, Save freezes it, and after that editing
  # a picker edits the vacation itself (owner, 2026-12-27).
  vacation = [
    {
      type = "heading";
      heading = "Vacation";
      icon = "mdi:bag-suitcase";
    }
    {
      type = "markdown";
      content = ''
        {%- set st = states('${scheduleState}') -%}
        {%- set s = as_datetime(states('${startAt}')) -%}
        {%- set e = as_datetime(states('${endAt}')) -%}
        {%- set fmt = '%a %-d %b, %H:%M' -%}
        {%- set left = (state_attr('${startAt}', 'timestamp') or 0) - as_timestamp(now()) -%}
        {%- if st == 'active' -%}
        **On vacation.** Started {{ s.strftime(fmt) if s else 'at an unknown time' }}, back {{ e.strftime(fmt) if e else 'at a time not set' }}.

        Arriving home ends it. The return time still drives the return-day mop, so move it if you are delayed.
        {%- elif st == 'pending' -%}
        **Vacation pending:** {{ s.strftime(fmt) if s else 'not set' }} to {{ e.strftime(fmt) if e else 'not set' }}.

        It starts ${soon "left"}, once you have been away for 5 minutes. You get the readiness check 10 minutes before.
        {%- else -%}
        **No vacation pending.** The times below default to 30 minutes from now, and 24 hours after that; change either, then Save.
        {%- endif -%}'';
    }
    # Before it starts, both halves move. Once it is running, the start is
    # history and only the return time is still worth editing.
    (whenIsNot "active" {
      type = "entities";
      entities = [
        startAt
        endAt
      ];
    })
    (whenIs "active" {
      type = "entities";
      entities = [ endAt ];
    })
    (whenIs "idle" (
      pressButton "Save vacation" "mdi:content-save-check" "green" "input_button.vacation_save"
    ))
    (whenIsNot "idle" (
      pressButton
        "{{ 'End vacation now' if is_state('${scheduleState}', 'active') else 'Cancel vacation' }}"
        "mdi:calendar-remove"
        "red"
        "input_button.vacation_cancel"
    ))
  ];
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
        ]
        ++ map (id: {
          type = "custom:mushroom-lock-card";
          entity = id;
          secondary_info = "last-changed";
        }) lockIds
        ++ [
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
        cards = vacation;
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
            ]
            ++ lockIds
            ++ [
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
