# Vacation: the house mode for a long absence (./house-mode.nix).
# agent-docs/plans/PLAN_15_VACATION_MODE.md.
#
# The house is empty but for the cat (owner, 2026-12-18). Chosen by hand;
# arriving home ends it.
#
# - binary_sensor.vacation_mode is the mode as a binary sensor, which Home
#   Assistant's Prometheus exporter can export (it has no input_select
#   handler). Alertmanager's vacation mute reads it
#   (modules/monitoring/master/alert-rules/meta-alerts.yaml).
# - input_datetime.vacation_return is when the owner expects to be back.
#   It does not end Vacation.
# - With nobody home, anything that opens, unlocks or disarms is pushed to
#   the iPhone, saying who did it when Home Assistant knows. The owner may
#   let someone in remotely (owner, 2026-12-18): nothing here locks or arms
#   against him, but a door left unlocked or an alarm left disarmed for 30
#   minutes is pushed again.
#
# The motion sensors are left out (the cat), and so are the eight Z-Wave
# NAS-DS01Z door/window sensors, which are probably not real sensors (owner,
# 2026-12-18). Inside, Frigate's person alerts already push in any mode but
# Home (./house-mode.nix).
_:
let
  mode = "input_select.house_mode";
  vacation = "Vacation";
  alarm = "alarm_control_panel.alarm_panel";
  lock = "lock.front_door";

  # Alarm.com's contacts (./alarmdotcom): on is open.
  contacts = map (n: "binary_sensor.${n}") [
    "front_door"
    "back_door"
    "garage_door"
    "side_garage_door"
    "kitchen_window"
    "living_room_window"
    "master_bedroom_window"
    "master_bathroom_window"
    "office_window"
    "office_window_2"
    "office_window_3"
  ];

  onVacation = {
    condition = "state";
    entity_id = mode;
    state = vacation;
  };

  push = title: message: {
    action = "notify.mobile_app_iphone";
    data = {
      inherit title message;
      data.push.interruption-level = "time-sensitive";
    };
    continue_on_error = true;
  };
in
{
  services.home-assistant.config = {
    template = [
      {
        binary_sensor = [
          {
            name = "Vacation mode";
            unique_id = "vacation_mode";
            icon = "mdi:bag-suitcase";
            state = "{{ is_state('${mode}', '${vacation}') }}";
          }
        ];
      }
    ];

    # No `initial`, so it survives a restart.
    input_datetime.vacation_return = {
      name = "Back from vacation";
      icon = "mdi:airplane-landing";
      has_date = true;
      has_time = true;
    };

    automation = [
      {
        id = "vacation_entry_push";
        alias = "Vacation: push anything that opens, unlocks or disarms";
        mode = "queued";
        triggers = [
          {
            trigger = "state";
            entity_id = contacts;
            from = "off";
            to = "on";
          }
          {
            trigger = "state";
            entity_id = lock;
            to = "unlocked";
          }
          {
            trigger = "state";
            entity_id = "cover.garage_door";
            to = [
              "opening"
              "open"
            ];
          }
          {
            trigger = "state";
            entity_id = alarm;
            to = "disarmed";
          }
          # The siren's tamper switch.
          {
            trigger = "state";
            entity_id = "binary_sensor.siren_tamper";
            from = "off";
            to = "on";
          }
          # A press (./reolink.nix). Apple Home rings for it too (./homekit.nix).
          {
            trigger = "state";
            entity_id = "binary_sensor.doorbell_visitor";
            from = "off";
            to = "on";
          }
        ];
        conditions = [ onVacation ];
        actions = [
          {
            variables = {
              what = ''
                {%- set e = trigger.entity_id -%}
                {%- if e == '${lock}' -%}The front door was unlocked
                {%- elif e == 'cover.garage_door' -%}The garage door is {{ trigger.to_state.state }}
                {%- elif e == '${alarm}' -%}The alarm was disarmed
                {%- elif e == 'binary_sensor.siren_tamper' -%}The siren's tamper switch tripped
                {%- elif e == 'binary_sensor.doorbell_visitor' -%}Someone rang the doorbell
                {%- else -%}{{ trigger.to_state.name }} opened
                {%- endif -%}'';
              # A command from the app or dashboard carries its user; an
              # automation's carries a parent. Neither means a keypad, a key,
              # the Alarm.com or myQ app, or a hand on the door.
              by = ''
                {%- set c = trigger.to_state.context -%}
                {%- if c.user_id -%}by {{ (states.person | selectattr('attributes.user_id', 'eq', c.user_id) | map(attribute='name') | list + ['a Home Assistant user']) | first }}
                {%- elif c.parent_id -%}by a Home Assistant automation
                {%- else -%}not from Home Assistant
                {%- endif -%}'';
            };
          }
          (push "{{ what }}" "{{ what }} while the house is on Vacation ({{ by }}).")
        ];
      }

      # A let-in left open. A restart cancels a pending `for`, so the same
      # check also runs at start.
      {
        id = "vacation_still_open";
        alias = "Vacation: push a door left unlocked or the alarm left disarmed";
        triggers = [
          {
            trigger = "state";
            entity_id = lock;
            to = "unlocked";
            "for".minutes = 30;
          }
          {
            trigger = "state";
            entity_id = alarm;
            to = "disarmed";
            "for".minutes = 30;
          }
          {
            trigger = "homeassistant";
            event = "start";
          }
        ];
        conditions = [
          onVacation
          {
            condition = "template";
            value_template = ''
              {{ (is_state('${lock}', 'unlocked') and now() - states.${lock}.last_changed >= timedelta(minutes=30))
                 or (is_state('${alarm}', 'disarmed') and now() - states.${alarm}.last_changed >= timedelta(minutes=30)) }}'';
          }
        ];
        actions = [
          (push "House left open" ''
            {%- set open = [] -%}
            {%- if is_state('${lock}', 'unlocked') %}{% set open = open + ['the front door is unlocked'] %}{% endif -%}
            {%- if is_state('${alarm}', 'disarmed') %}{% set open = open + ['the alarm is disarmed'] %}{% endif -%}
            On Vacation, {{ open | join(' and ') }}, for 30 minutes or more.'')
        ];
      }
    ];
  };
}
