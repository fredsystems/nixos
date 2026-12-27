# Vacation: the house mode for a long absence (./house-mode.nix).
# agent-docs/plans/PLAN_15_VACATION_MODE.md.
#
# The house is empty but for the cat (owner, 2026-12-18). Arriving home ends
# it.
#
# Vacation is *scheduled*, not chosen at the moment of leaving (owner,
# 2026-12-27, after the first trip): remembering to select it from the car is
# the step most likely to be forgotten, and the first trip showed why -- the
# house sat in plain Away for 17 minutes after the owner left. So:
#
# - input_datetime.vacation_start and input_datetime.vacation_end are the
#   window. sensor.vacation_schedule_state is idle, pending or active.
# - While idle, vacation_defaults_refresh keeps the pair at a sensible
#   proposal -- start now + 30 minutes, end now + 24 hours -- so opening the
#   Security tab never shows a stale date, which is exactly what the first
#   trip did (it restored 2026-12-18, the day the helpers were built). It
#   only rewrites a *stale* pair, so a value edited into the future stays
#   put until Saved.
# - input_button.vacation_save freezes the window (idle -> pending);
#   input_button.vacation_cancel clears it, and ends Vacation if it is
#   running.
# - vacation_activate arms at the start time, but only once Home Assistant
#   agrees the owner has left, which is the house mode being Away:
#   house_mode_leave sets that after 5 minutes outside the home zone, so the
#   debounce is not duplicated here. Still home at the start time means the
#   schedule stays pending and arms on leaving instead.
# - vacation_prearm pushes 10 minutes before the start with the readiness
#   report and, above all, whether the start would fail.
#
# Other entities:
#
# - binary_sensor.vacation_mode is the mode as a binary sensor, which Home
#   Assistant's Prometheus exporter can export (it has no input_select
#   handler). Alertmanager's vacation mute reads it
#   (modules/monitoring/master/alert-rules/meta-alerts.yaml).
# - input_datetime.vacation_end is when the owner expects to be back. It does
#   not end Vacation (owner, 2026-12-27): a delayed flight must not unmute
#   the fleet and stop the lights while the house is still empty. It drives
#   the return-day mop (./ecovacs) and the push text.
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
# script.vacation_readiness is the one readiness check, called twice: once
# before the start (phase prearm) and once after entry (phase entry). The
# phase decides which checks apply, because the two moments differ -- before
# leaving, the front door is open and the alarm is disarmed because the owner
# is walking out of it, so naming either would be noise on every single trip.
{
  config,
  lib,
  pkgs,
  ...
}:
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

  # ./house-mode.nix owns these; named here because a Jinja template cannot
  # read that module's `let`.
  mode = "input_select.house_mode";
  vacation = "Vacation";
  away = "Away";
  home = "Home";
  person = "person.fred";

  alarm = "alarm_control_panel.alarm_panel";

  # Every deadbolt, from ./devices.nix, with the door's own name for the
  # pushes below, so a lock added there is checked and reported here without
  # editing this file. Derived rather than listed, like ./away.nix's
  # `declared`.
  locks = lib.concatMap (
    d:
    map (e: {
      inherit (e) entityId;
      label = lib.toLower d.name;
    }) (lib.filter (e: e.domain == "lock") d.entities)
  ) config.services.home-assistant-reconciler.devices;

  lockIds = map (l: l.entityId) locks;

  # Each lock named individually rather than looped over in Jinja: a `set`
  # inside a `{% for %}` is scoped to the loop and discarded at {% endfor %},
  # which is exactly the bug that cost this check every door and window
  # (fixed in 00785d04, now rejected by flake/dev/ha-templates-check.py).
  lockNotLocked = lib.concatMapStrings (
    l:
    "{%- if not is_state('${l.entityId}', 'locked') %}{% set ns.p = ns.p + ['the ${l.label} is ' ~ states('${l.entityId}')] %}{% endif -%}\n"
  ) locks;

  lockUnlocked = lib.concatMapStrings (
    l:
    "{%- if is_state('${l.entityId}', 'unlocked') %}{% set open = open + ['the ${l.label} is unlocked'] %}{% endif -%}\n"
  ) locks;

  anyUnlocked = lib.concatMapStringsSep " or " (l: "is_state('${l.entityId}', 'unlocked')") locks;

  # Which door it was, for the "something opened" push. `elif` branches, so
  # the chain they join keeps one `if` however many locks there are.
  whichLock = lib.concatMapStrings (
    l: "{%- elif e == '${l.entityId}' -%}The ${l.label} was unlocked\n"
  ) locks;

  startAt = "input_datetime.vacation_start";
  endAt = "input_datetime.vacation_end";
  scheduled = "input_boolean.vacation_scheduled";
  scheduleState = "sensor.vacation_schedule_state";

  # How long before the start the warning push goes out.
  prearmOffset = "-00:10:00";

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

  # Both halves of the window as "Sat 26 Dec, 12:00". An unset helper reads
  # as unknown, which as_datetime returns none for.
  when =
    entity:
    "{{ as_datetime(states('${entity}')).strftime('%a %-d %b, %H:%M') if as_datetime(states('${entity}')) else 'not set' }}";

  # "in 3 days", "in 4 hours", "in 25 minutes", "now" -- for a timestamp in
  # the future. Past reads as "now", which is what a start already due means.
  #
  # The opening tag deliberately has no left-trim dash: this is interpolated
  # mid-sentence ("It starts ..."), and {%- would eat the space before it.
  until = entity: ''
    {% set s = (state_attr('${entity}', 'timestamp') or 0) - as_timestamp(now()) -%}
    {%- if s < 60 %}now
    {%- elif s < 5400 %}in {{ (s / 60) | round | int }} minutes
    {%- elif s < 172800 %}in {{ (s / 3600) | round | int }} hours
    {%- else %}in {{ (s / 86400) | round | int }} days
    {%- endif -%}'';

  # A window that cannot be used: either half unset, or an end that does not
  # follow the start.
  invalidWindow = ''
    {%- set s = state_attr('${startAt}', 'timestamp') -%}
    {%- set e = state_attr('${endAt}', 'timestamp') -%}
    {{ s is none or e is none or e <= s }}'';

  # The readiness report, as script.vacation_readiness returns it, into
  # `report`. continue_on_error, so a failed check still pushes something.
  readiness = phase: {
    action = "script.vacation_readiness";
    data.phase = phase;
    response_variable = "report";
    continue_on_error = true;
  };

  # What the report found, or a line saying the report itself failed. A bare
  # Jinja expression, with no braces of its own: it is always embedded in
  # another template's, and nesting a {{ }} inside one is the error the
  # home-assistant-templates check exists to catch.
  problems = "(report.problems if report is defined and report is mapping else ['the readiness check did not run'])";

  # The warning that goes out 10 minutes before the start, and on a Save with
  # less lead than that. The owner asked for the would-it-fail reason to be
  # in the push itself (2026-12-27), so being home leads, before the list.
  prearmMessage = ''
    ${when startAt} to ${when endAt}.
    {%- if is_state('${person}', 'home') %} You are still home, so it will start once you have been away for 5 minutes.
    {%- elif not is_state('${mode}', '${away}') %} The house is {{ states('${mode}') }}, so it will start once it is ${away}.
    {%- else %} You are away, so it will start on time.{% endif %}
    {%- set p = ${problems} %}
    {% if p | length > 0 %}Still to fix: {{ p | join('; ') }}.{% else %}Nothing else to fix.{% endif %}
    Empty the vacuum's dirty-water tank and fill the clean one.'';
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

        # Three states, not two booleans: active is the house mode itself, so
        # there is no second source of truth for "on vacation", and the
        # dashboard and the automations below branch on one value.
        sensor = [
          {
            name = "Vacation schedule state";
            unique_id = "vacation_schedule_state";
            icon = "mdi:calendar-clock";
            state = ''
              {%- if is_state('${mode}', '${vacation}') %}active
              {%- elif is_state('${scheduled}', 'on') %}pending
              {%- else %}idle
              {%- endif -%}'';
          }
        ];
      }
    ];

    # No `initial` on any of these, so a saved window survives a restart.
    input_datetime = {
      vacation_start = {
        name = "Vacation starts";
        icon = "mdi:airplane-takeoff";
        has_date = true;
        has_time = true;
      };
      vacation_end = {
        name = "Back from vacation";
        icon = "mdi:airplane-landing";
        has_date = true;
        has_time = true;
      };
    };

    input_boolean.vacation_scheduled = {
      name = "Vacation scheduled";
      icon = "mdi:calendar-check";
    };

    input_button = {
      vacation_save = {
        name = "Save vacation";
        icon = "mdi:content-save-check";
      };
      vacation_cancel = {
        name = "Cancel vacation";
        icon = "mdi:calendar-remove";
      };
    };

    script.vacation_readiness = {
      alias = "Vacation: list whatever is not ready";
      mode = "restart";
      fields.phase = {
        name = "Phase";
        description = "prearm, before the owner leaves, or entry, once Vacation has begun.";
        required = true;
        selector.select.options = [
          "prearm"
          "entry"
        ];
      };
      sequence = [
        {
          action = "shell_command.vacation_readiness_alerts";
          response_variable = "alerts";
          continue_on_error = true;
        }
        {
          # The lock, the garage and the alarm are only checked on entry: ten
          # minutes before leaving the owner is still inside, so the door is
          # open, the garage is about to be, and Away has not armed yet.
          # A namespace, not a plain list: Jinja scopes a `set` inside a
          # `for` to the loop, so the contact loop's additions were silently
          # dropped and an open door or window was never reported. (The `if`
          # blocks were fine -- those are not a new scope.) Same idiom as
          # ./presence-simulation.nix.
          variables.report.problems = ''
            {%- set ns = namespace(p=[]) -%}
            {%- set back = state_attr('${endAt}', 'timestamp') -%}
            {%- if back is none or back <= as_timestamp(now()) %}{% set ns.p = ns.p + ['the return time is not in the future'] %}{% endif -%}
            {%- for c in ${builtins.toJSON contacts} if not is_state(c, 'off') %}{% set ns.p = ns.p + [(state_attr(c, 'friendly_name') or c) ~ ' ' ~ ('open' if is_state(c, 'on') else states(c))] %}{% endfor -%}
            {%- if phase == 'entry' -%}
            ${lockNotLocked}
            {%- if not is_state('cover.garage_door', 'closed') %}{% set ns.p = ns.p + ['the garage door is ' ~ states('cover.garage_door')] %}{% endif -%}
            {%- if not is_state('${alarm}', 'armed_home') %}{% set ns.p = ns.p + ['the alarm is ' ~ states('${alarm}')] %}{% endif -%}
            {%- endif -%}
            {%- if alerts is not defined or alerts.returncode != 0 %}{% set ns.p = ns.p + ['Alertmanager could not be asked for alerts'] %}
            {%- elif alerts.stdout %}{% set ns.p = ns.p + ['alerts: ' ~ alerts.stdout] %}{% endif -%}
            {{ ns.p }}'';
        }
        {
          stop = "";
          response_variable = "report";
        }
      ];
    };

    automation = [
      # While no vacation is pending, the pair holds a live proposal rather
      # than whatever was last used, so the Security tab never offers a date
      # from a previous trip (owner, 2026-12-27). The two halves have
      # independent rules, because they are stale for different reasons and
      # neither may throw away the other's edit:
      #
      # - The start exists to leave enough time to get out of the house, so
      #   it has to stay about 30 minutes out rather than decay towards now.
      #   It is rewritten once it is under 20 minutes away, which costs a
      #   write about every 10 minutes while idle. The only edit that
      #   overrides is one under 20 minutes, and that intent is better served
      #   by pressing Save on the standing proposal: vacation_save treats a
      #   start already due as "I am leaving now".
      # - The end is only a suggestion, so a few minutes of drift does not
      #   matter and it is never rewritten for being old -- only for no
      #   longer following the start, which is not a usable window anyway.
      #   So an end edited to next Friday survives every start refresh.
      {
        id = "vacation_defaults_refresh";
        alias = "Vacation: keep the proposed window fresh while none is pending";
        mode = "single";
        max_exceeded = "silent";
        triggers = [
          {
            trigger = "time_pattern";
            minutes = "/1";
          }
          {
            trigger = "homeassistant";
            event = "start";
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = scheduleState;
            state = "idle";
          }
        ];
        # Each write re-reads the state rather than trusting the condition
        # above: a Save landing between the two would otherwise have its
        # window overwritten by a refresh already past its conditions.
        actions = [
          {
            "if" = [
              {
                condition = "template";
                value_template = ''
                  {%- set s = state_attr('${startAt}', 'timestamp') -%}
                  {{ is_state('${scheduleState}', 'idle')
                     and (s is none or s - as_timestamp(now()) < 1200) }}'';
              }
            ];
            "then" = [
              {
                action = "input_datetime.set_datetime";
                target.entity_id = startAt;
                data.datetime = "{{ (now() + timedelta(minutes=30)).strftime('%Y-%m-%d %H:%M:00') }}";
              }
            ];
          }
          # Read after the block above, so a start just refreshed is the one
          # this follows.
          {
            "if" = [
              {
                condition = "template";
                value_template = ''
                  {%- set s = state_attr('${startAt}', 'timestamp') -%}
                  {%- set e = state_attr('${endAt}', 'timestamp') -%}
                  {{ is_state('${scheduleState}', 'idle')
                     and s is not none and (e is none or e <= s) }}'';
              }
            ];
            "then" = [
              {
                action = "input_datetime.set_datetime";
                target.entity_id = endAt;
                data.datetime = "{{ (as_datetime(states('${startAt}')) + timedelta(hours=24)).strftime('%Y-%m-%d %H:%M:00') }}";
              }
            ];
          }
        ];
      }

      # Save freezes the window. A start already due is not an error -- it
      # means "I am leaving now" -- but an end that does not follow it is,
      # because the return-day mop and the readiness check both read it.
      {
        id = "vacation_save";
        alias = "Vacation: save the window";
        mode = "restart";
        triggers = [
          {
            trigger = "state";
            entity_id = "input_button.vacation_save";
          }
        ];
        conditions = [
          # A press sets the button to the time of the press. An input_button
          # does not restore, so it is added as unknown on every restart,
          # which is a state change into unknown and not a press. The first
          # real press comes *from* unknown, so this has to test to_state.
          {
            condition = "template";
            value_template = "{{ trigger.to_state.state not in ['unknown', 'unavailable'] }}";
          }
        ];
        actions = [
          {
            variables = {
              s = "{{ state_attr('${startAt}', 'timestamp') }}";
              e = "{{ state_attr('${endAt}', 'timestamp') }}";
            };
          }
          {
            "if" = [
              {
                condition = "template";
                value_template = "{{ s is none or e is none or e <= s or e <= as_timestamp(now()) }}";
              }
            ];
            "then" = [
              (push "Vacation not saved" "{% if s is none or e is none %}Set both a start and an end.{% elif e <= s %}The return time is before the start.{% else %}The return time has already passed.{% endif %}")
              { stop = "The window is not usable"; }
            ];
          }
          {
            action = "input_boolean.turn_on";
            target.entity_id = scheduled;
          }
          # Saved with less than the warning's lead time left, so the warning
          # would never fire: give it now instead.
          {
            "if" = [
              {
                condition = "template";
                value_template = "{{ s - as_timestamp(now()) <= 600 }}";
              }
            ];
            "then" = [
              (readiness "prearm")
              (push "Vacation starts ${until startAt}" prearmMessage)
            ];
            "else" = [
              (push "Vacation saved" "${when startAt} to ${when endAt}. It starts ${until startAt}, and you will get the readiness check 10 minutes before.")
            ];
          }
        ];
      }

      # Cancel clears the schedule, and ends a Vacation that is running
      # (owner, 2026-12-27): one button, one meaning. Back to Home if the
      # owner is home, otherwise Away, which leaves the house armed.
      {
        id = "vacation_cancel";
        alias = "Vacation: cancel the window";
        mode = "restart";
        triggers = [
          {
            trigger = "state";
            entity_id = "input_button.vacation_cancel";
          }
        ];
        conditions = [
          # A restart adds the button as unknown; see vacation_save.
          {
            condition = "template";
            value_template = "{{ trigger.to_state.state not in ['unknown', 'unavailable'] }}";
          }
        ];
        actions = [
          {
            action = "input_boolean.turn_off";
            target.entity_id = scheduled;
          }
          {
            "if" = [ onVacation ];
            "then" = [
              {
                action = "input_select.select_option";
                target.entity_id = mode;
                data.option = "{{ '${home}' if is_state('${person}', 'home') else '${away}' }}";
              }
              (push "Vacation ended" "The house is {{ states('${mode}') }}.")
            ];
            "else" = [
              (push "Vacation cancelled" "No vacation is pending.")
            ];
          }
        ];
      }

      # Editing a pending window goes straight to the helpers, so it bypasses
      # the checks vacation_save makes and can leave a window that is not
      # usable. A saved end is the owner's own value, so unlike an idle one
      # it is not quietly repaired -- this says so instead. The entry report
      # would catch it too, but only once the house is already on Vacation.
      {
        id = "vacation_window_invalid";
        alias = "Vacation: the saved window is no longer usable";
        mode = "restart";
        triggers = [
          {
            trigger = "state";
            entity_id = [
              startAt
              endAt
            ];
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = scheduleState;
            state = "pending";
          }
          {
            condition = "template";
            value_template = invalidWindow;
          }
        ];
        actions = [
          # Moving both halves is two edits, and the pair is inconsistent
          # between them. mode restart plus this delay means only a window
          # still unusable a minute later is worth a push.
          { delay.minutes = 1; }
          {
            condition = "state";
            entity_id = scheduleState;
            state = "pending";
          }
          {
            condition = "template";
            value_template = invalidWindow;
          }
          (push "Vacation window is not usable" ''
            {%- set s = state_attr('${startAt}', 'timestamp') -%}
            {%- set e = state_attr('${endAt}', 'timestamp') -%}
            {% if s is none or e is none %}The start or the return time is not set.
            {%- else %}The return time (${when endAt}) is not after the start (${when startAt}).{% endif %}
            The return-day mop and the readiness check read it, so fix it on the Security tab.'')
        ];
      }

      # Ten minutes out: everything the owner can still fix on his way out of
      # the door, and whether the start would work at all.
      #
      # Editing a pending start is a second way in. A time trigger only
      # registers a listener for a time still in the future, so moving the
      # start to inside the warning window leaves nothing to fire and the
      # trip would go unwarned. An edit that lands inside the window
      # therefore warns at once. Editing twice warns twice, which is right:
      # the report is about the start as it now stands.
      {
        id = "vacation_prearm";
        alias = "Vacation: warn before the start";
        mode = "restart";
        triggers = [
          {
            trigger = "time";
            at = {
              entity_id = startAt;
              offset = prearmOffset;
            };
            id = "due";
          }
          {
            trigger = "state";
            entity_id = startAt;
            id = "edited";
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = scheduleState;
            state = "pending";
          }
          # From the time trigger, always. From an edit, only once the time
          # trigger can no longer do it; an edit further out still has its
          # listener. The idle refresh rewrites the start constantly, but
          # the condition above keeps those out.
          {
            condition = "template";
            value_template = ''
              {%- set s = state_attr('${startAt}', 'timestamp') -%}
              {{ trigger.id == 'due' or (s is not none and s - as_timestamp(now()) <= 600) }}'';
          }
        ];
        actions = [
          (readiness "prearm")
          (push "Vacation starts ${until startAt}" prearmMessage)
        ];
      }

      # The start arms Vacation, but only once Home Assistant agrees the
      # owner has gone, which is the mode being Away: house_mode_leave sets
      # that after 5 minutes outside the home zone (./house-mode.nix), so
      # that debounce is not repeated here. Still home at the start time
      # leaves the schedule pending, and leaving later arms it; the poll and
      # the start trigger cover a restart in between.
      {
        id = "vacation_activate";
        alias = "Vacation: start the scheduled vacation";
        mode = "single";
        max_exceeded = "silent";
        triggers = [
          {
            trigger = "time";
            at = startAt;
            id = "start";
          }
          {
            trigger = "state";
            entity_id = mode;
            to = away;
            id = "left";
          }
          {
            trigger = "time_pattern";
            minutes = "/5";
            id = "poll";
          }
          {
            trigger = "homeassistant";
            event = "start";
            id = "poll";
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = scheduleState;
            state = "pending";
          }
          {
            condition = "template";
            value_template = "{{ (state_attr('${startAt}', 'timestamp') or 0) <= as_timestamp(now()) }}";
          }
        ];
        actions = [
          {
            "if" = [
              {
                condition = "state";
                entity_id = mode;
                state = away;
              }
            ];
            "then" = [
              {
                action = "input_select.select_option";
                target.entity_id = mode;
                data.option = vacation;
              }
            ];
            # Only from the start trigger: the poll would otherwise repeat
            # this every 5 minutes until the owner leaves.
            "else" = [
              {
                condition = "trigger";
                id = "start";
              }
              (push "Vacation has not started" ''
                It was due ${when startAt}, but the house is {{ states('${mode}') }}
                {%- if is_state('${person}', 'home') %} and you are still home{% endif %}.
                It will start once you have been away for 5 minutes.'')
            ];
          }
        ];
      }

      # Arriving home, or Cancel, ends Vacation; either way the schedule is
      # spent, so the Security tab goes back to offering a fresh window.
      {
        id = "vacation_finished";
        alias = "Vacation: the schedule is spent";
        triggers = [
          {
            trigger = "state";
            entity_id = mode;
            from = vacation;
          }
        ];
        conditions = [
          {
            condition = "template";
            value_template = "{{ trigger.to_state.state not in ['unknown', 'unavailable'] }}";
          }
        ];
        actions = [
          {
            action = "input_boolean.turn_off";
            target.entity_id = scheduled;
          }
        ];
      }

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
          (readiness "entry")
          (push "{{ 'Ready for Vacation' if ${problems} | length == 0 else 'Vacation: not ready' }}" ''
            {%- set p = ${problems} -%}
            {%- if p | length > 0 %}{{ p | join('; ') }}.{% else %}Closed, locked and armed, and nothing alerting.{% endif %}
            Back ${when endAt}. Empty the vacuum's dirty-water tank and fill the clean one.'')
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
            entity_id = lockIds;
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
                {%- if e == 'cover.garage_door' -%}The garage door is {{ trigger.to_state.state }}
                ${whichLock}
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
            entity_id = lockIds;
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
            value_template = "{{ ${anyUnlocked} or is_state('${alarm}', 'disarmed') }}";
          }
          (push "House left open" ''
            {%- set open = [] -%}
            ${lockUnlocked}
            {%- if is_state('${alarm}', 'disarmed') %}{% set open = open + ['the alarm is disarmed'] %}{% endif -%}
            On Vacation, {{ open | join(' and ') }}{{ ', found after Home Assistant restarted' if trigger.id == 'start' else ', for 30 minutes or more' }}.'')
        ];
      }
    ];
  };
}
