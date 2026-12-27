# Automations and scripts, declared here rather than in the UI, so the UI
# shows them read-only. agent-docs/plans/PLAN_06_HOME_ASSISTANT.md.
#
# Lights are targeted by area where the intent is "the lights in these
# rooms", so a light added to ./devices.nix later is covered without editing
# this file. Area IDs are the area names slugged, as Home Assistant makes them.
{ config, lib, ... }:
let
  slug = name: lib.toLower (lib.replaceStrings [ " " ] [ "_" ] name);
  areas = map slug config.services.home-assistant-reconciler.areas;

  # Alarm.com's panel (./alarmdotcom). Only ever armed STAY from here.
  alarm = "alarm_control_panel.alarm_panel";

  # Every deadbolt, from ./devices.nix, with the door's own name for the
  # messages below: a lock added there is secured, reported and listed here
  # without editing this file. Derived rather than listed, like away.nix's
  # `declared` and presence-simulation.nix's.
  locks = lib.concatMap (
    d:
    map (e: {
      inherit (e) entityId;
      label = lib.toLower d.name;
    }) (lib.filter (e: e.domain == "lock") d.entities)
  ) config.services.home-assistant-reconciler.devices;

  lockIds = map (l: l.entityId) locks;

  # Each lock named individually rather than looped over in Jinja: a `set`
  # inside a `{% for %}` is scoped to the loop and silently discarded, which
  # is the bug flake/dev/ha-templates-check.py now rejects outright.
  lockProblems = lib.concatMapStrings (
    l:
    "{%- if not is_state('${l.entityId}', 'locked') %}{% set problems = problems + ['the ${l.label} is ' ~ states('${l.entityId}')] %}{% endif -%}\n"
  ) locks;

  # Everything Good Night secures, as a bare template expression; each use
  # wraps it in {{ }} once.
  secured =
    "is_state('cover.garage_door', 'closed') and "
    + lib.concatMapStringsSep " and " (l: "is_state('${l.entityId}', 'locked')") locks
    + " and is_state('${alarm}', 'armed_home')";

  # Not on Vacation unless Fred is home (agent-docs/plans/PLAN_15_VACATION_MODE.md):
  # Good Night or Good Morning run through Siri from a hotel must neither end
  # Vacation nor fight the presence simulation over the lights. Unknown is
  # not home here, so a glitch keeps Vacation.
  notOnVacationAway = {
    condition = "template";
    value_template = "{{ not is_state('input_select.house_mode', 'Vacation') or is_state('person.fred', 'home') }}";
  };

  # A random delay of 0 to 15 minutes, in seconds, chosen each time.
  jitter = {
    delay.seconds = "{{ range(0, 901) | random }}";
  };
in
{
  services.home-assistant.config = {
    automation = [
      # On between 30 and 15 minutes before sunset, off between 30 and 45
      # minutes after sunrise: the sun trigger fires at the window's start
      # and the jitter places the switch somewhere in its first 15 minutes,
      # so the porch does not switch at the same minute every day.
      {
        id = "front_porch_light_on_before_sunset";
        alias = "Front porch light on before sunset";
        triggers = [
          {
            trigger = "sun";
            event = "sunset";
            offset = "-00:30:00";
          }
        ];
        actions = [
          jitter
          {
            action = "light.turn_on";
            target.entity_id = "light.front_porch_light";
          }
        ];
      }
      {
        id = "front_porch_light_off_after_sunrise";
        alias = "Front porch light off after sunrise";
        triggers = [
          {
            trigger = "sun";
            event = "sunrise";
            offset = "00:30:00";
          }
        ];
        actions = [
          jitter
          {
            action = "light.turn_off";
            target.entity_id = "light.front_porch_light";
          }
        ];
      }

      # A garbage disposal left running is a fault, not a use.
      #
      # A restart or an automation reload cancels the pending two minutes,
      # and the state trigger does not fire again for a disposal that is
      # already on. So a check every minute, at start and after a reload,
      # turns off a disposal that has been on two minutes by then.
      {
        id = "garbage_disposal_off_after_2_minutes";
        alias = "Garbage disposal off after 2 minutes";
        triggers = [
          {
            trigger = "state";
            entity_id = "switch.garbage_disposal";
            to = "on";
            for.minutes = 2;
          }
          {
            trigger = "time_pattern";
            minutes = "/1";
          }
          {
            trigger = "homeassistant";
            event = "start";
          }
          {
            trigger = "event";
            event_type = "automation_reloaded";
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = "switch.garbage_disposal";
            state = "on";
            for.minutes = 2;
          }
        ];
        actions = [
          {
            action = "switch.turn_off";
            target.entity_id = "switch.garbage_disposal";
          }
        ];
      }
    ];

    # Run from Home Assistant, or from Siri and the Home app through the
    # HomeKit bridge. Both set the house mode (./house-mode.nix): Good Night
    # arms the indoor cameras; Good Morning, with Fred home, disarms
    # them and renews the 18-hour expiry, even when already Home. The mode
    # names are house-mode.nix's, which checks these against them.
    script = {
      good_night = {
        alias = "Good Night";
        icon = "mdi:weather-night";
        sequence = [
          # On Vacation with Fred away it still locks, closes and arms, but
          # keeps the mode and leaves the lights to the presence simulation.
          {
            "if" = [ notOnVacationAway ];
            "then" = [
              {
                action = "input_select.select_option";
                target.entity_id = "input_select.house_mode";
                data.option = "Asleep";
              }
              # Neither step is fatal to the other: a light that fails still
              # leaves the door locked, a lock out of reach the lights off.
              {
                action = "light.turn_off";
                target.area_id = lib.remove "front_porch" areas;
                continue_on_error = true;
              }
            ];
          }
          # Good Night locks every deadbolt. Only ./house-mode.nix's arrival
          # unlocks anything, and only the laundry room door.
          {
            action = "lock.lock";
            target.entity_id = lockIds;
            continue_on_error = true;
          }
          # The garage door (MyQ) closes; its own safety beam still stops
          # it on an obstruction.
          {
            action = "cover.close_cover";
            target.entity_id = "cover.garage_door";
            continue_on_error = true;
          }
          # STAY, never AWAY: STAY bypasses the indoor motion sensors, which
          # the pets would trip (owner, 2026-11-27).
          {
            action = "alarm_control_panel.alarm_arm_home";
            target.entity_id = alarm;
            continue_on_error = true;
          }
          # Make sure: give the cloud services a few minutes, then say what
          # did not happen.
          {
            wait_template = "{{ ${secured} }}";
            timeout.minutes = 3;
            continue_on_timeout = true;
          }
          {
            "if" = [
              {
                condition = "template";
                value_template = "{{ not (${secured}) }}";
              }
            ];
            "then" = [
              {
                action = "notify.mobile_app_iphone";
                data = {
                  title = "Good Night: not all secured";
                  message = ''
                    {%- set problems = [] -%}
                    {%- if not is_state('cover.garage_door', 'closed') %}{% set problems = problems + ['the garage door is ' ~ states('cover.garage_door')] %}{% endif -%}
                    ${lockProblems}
                    {%- if not is_state('${alarm}', 'armed_home') %}{% set problems = problems + ['the alarm is ' ~ states('${alarm}')] %}{% endif -%}
                    After 3 minutes {{ problems | join(', ') }}.'';
                  data.push.interruption-level = "time-sensitive";
                };
                continue_on_error = true;
              }
            ];
          }
        ];
      };

      good_morning = {
        alias = "Good Morning";
        icon = "mdi:weather-sunny";
        sequence = [
          # Lights first: the alarm disarm below waits on Alarm.com, which
          # waits on the panel, and holds the script for up to 30 seconds.
          # A light that fails must not keep the house armed. On Vacation
          # with Fred away the presence simulation owns the lights.
          {
            "if" = [ notOnVacationAway ];
            "then" = [
              {
                action = "light.turn_on";
                # light.turn_on: lights only, so the rooms' fans never start.
                target.area_id = [
                  "master_bedroom"
                  "living_room"
                  "kitchen"
                  "upstairs_hallway"
                ];
                continue_on_error = true;
              }
              {
                action = "light.turn_on";
                target.entity_id = "light.master_vanity";
                continue_on_error = true;
              }
            ];
          }
          # Disarms (cameras and alarm) only with Fred home: run through Siri
          # away from home, it still turns the lights on but leaves both
          # armed.
          {
            "if" = [
              {
                condition = "state";
                entity_id = "person.fred";
                state = "home";
              }
            ];
            "then" = [
              {
                action = "input_select.select_option";
                target.entity_id = "input_select.house_mode";
                data.option = "Home";
              }
              {
                # The full duration: without it a timer restored after a
                # restart would resume its remaining time.
                action = "timer.start";
                target.entity_id = "timer.house_awake_expiry";
                data.duration = "18:00:00";
              }
              {
                action = "alarm_control_panel.alarm_disarm";
                target.entity_id = alarm;
                continue_on_error = true;
              }
            ];
          }
        ];
      };
    };
  };

  assertions = [
    {
      assertion = lib.all (a: lib.elem a areas) [
        "front_porch"
        "master_bedroom"
        "living_room"
        "kitchen"
        "upstairs_hallway"
      ];
      message = "corehub: an area automations.nix targets is no longer declared in devices.nix.";
    }
  ];
}
