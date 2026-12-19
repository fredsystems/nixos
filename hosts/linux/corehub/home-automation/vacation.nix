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
#
# On becoming Vacation, once the alarm has had time to arm, one push says
# whether the house is ready: the return date set, everything closed, locked
# and armed, and no alert firing that would still page while away, nor any
# certificate or Tailscale key due to expire within 21 days (those warnings
# are muted on Vacation).
{ lib, pkgs, ... }:
let
  # Alertmanager's active alerts, inhibited included, that matter on
  # Vacation: those labelled keep, and the 21-day expiry warnings, which are
  # muted while away. One line, empty when there are none.
  readinessAlerts = pkgs.writeShellApplication {
    name = "vacation-readiness-alerts";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      curl -sf -m 10 'http://127.0.0.1:9093/api/v2/alerts?active=true' | jq -r '
        [.[] | select((.labels.severity // "") != "none")
          | select(.labels.vacation == "keep"
              or (.labels.alertname | IN("TailscaleKeyExpiringSoon", "TailscaleAuthKeyExpiringSoon", "BlackboxCertExpiringSoon")))
          | "\(.labels.alertname) (\(.labels.hostname // .labels.host // .labels.instance // "fleet"))"]
        | unique | join(", ")'
    '';
  };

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
  services.home-assistant.extraComponents = [ "shell_command" ];

  services.home-assistant.config = {
    shell_command.vacation_readiness_alerts = lib.getExe readinessAlerts;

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
        id = "vacation_readiness";
        alias = "Vacation: say whether the house is ready";
        mode = "restart";
        triggers = [
          {
            trigger = "state";
            entity_id = mode;
            to = vacation;
          }
        ];
        actions = [
          # Away arms the alarm in about 90 seconds (./house-mode.nix), and
          # the VacationMode alert needs a scrape and an evaluation.
          { delay.minutes = 4; }
          onVacation
          {
            action = "shell_command.vacation_readiness_alerts";
            response_variable = "alerts";
            continue_on_error = true;
          }
          {
            variables = {
              problems = ''
                {%- set p = [] -%}
                {%- set back = state_attr('input_datetime.vacation_return', 'timestamp') -%}
                {%- if back is none or back <= as_timestamp(now()) %}{% set p = p + ['the return date is not set in the future'] %}{% endif -%}
                {%- for c in ${builtins.toJSON contacts} if not is_state(c, 'off') %}{% set p = p + [(state_attr(c, 'friendly_name') or c) ~ ' ' ~ ('open' if is_state(c, 'on') else states(c))] %}{% endfor -%}
                {%- if not is_state('${lock}', 'locked') %}{% set p = p + ['the front door is ' ~ states('${lock}')] %}{% endif -%}
                {%- if not is_state('cover.garage_door', 'closed') %}{% set p = p + ['the garage door is ' ~ states('cover.garage_door')] %}{% endif -%}
                {%- if not is_state('${alarm}', 'armed_home') %}{% set p = p + ['the alarm is ' ~ states('${alarm}')] %}{% endif -%}
                {%- if alerts is not defined or alerts.returncode != 0 %}{% set p = p + ['Alertmanager could not be asked for alerts'] %}
                {%- elif alerts.stdout %}{% set p = p + ['alerts: ' ~ alerts.stdout] %}{% endif -%}
                {{ p }}'';
            };
          }
          (push "{{ 'Ready for Vacation' if problems | length == 0 else 'Vacation: not ready' }}" "{%- if problems | length > 0 %}{{ problems | join('; ') }}.{% else %}Closed, locked and armed, and nothing alerting.{% endif %} Back {{ states('input_datetime.vacation_return') }}. Empty the vacuum's dirty-water tank and fill the clean one.")
        ];
      }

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

      # A let-in left open. A restart cancels a pending `for`, and the states
      # it starts with have a fresh last_changed, so after a restart the house
      # is checked once the integrations have had time to load, and pushed
      # without waiting the 30 minutes again.
      {
        id = "vacation_still_open";
        alias = "Vacation: push a door left unlocked or the alarm left disarmed";
        mode = "queued";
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
            id = "start";
          }
        ];
        conditions = [ onVacation ];
        actions = [
          {
            "if" = [
              {
                condition = "trigger";
                id = "start";
              }
            ];
            "then" = [ { delay.minutes = 3; } ];
          }
          onVacation
          {
            condition = "template";
            value_template = "{{ is_state('${lock}', 'unlocked') or is_state('${alarm}', 'disarmed') }}";
          }
          (push "House left open" ''
            {%- set open = [] -%}
            {%- if is_state('${lock}', 'unlocked') %}{% set open = open + ['the front door is unlocked'] %}{% endif -%}
            {%- if is_state('${alarm}', 'disarmed') %}{% set open = open + ['the alarm is disarmed'] %}{% endif -%}
            On Vacation, {{ open | join(' and ') }}{{ ', found after Home Assistant restarted' if trigger.id == 'start' else ', for 30 minutes or more' }}.'')
        ];
      }
    ];
  };
}
