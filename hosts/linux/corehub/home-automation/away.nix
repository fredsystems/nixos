# Lights and fans while the house is Away (./house-mode.nix). Plan 13,
# agent-docs/plans/PLAN_13_LIGHTS_OFF_ON_LEAVING.md.
#
# On becoming Away or Vacation, by leaving or chosen by hand, the loads in
# `offOnLeaving` that are on turn off, and the iPhone is told which. Only on the change: one
# turned on from the Home app or Siri while away stays on, and nothing turns
# back on on arriving.
#
# The evening pair is left on when leaving, so the house looks lived in.
# While Away it comes on about 30 minutes before sunset and goes off after
# midnight; leaving between midnight and sunrise turns it off as well (owner,
# 2026-12-04).
#
# Loads are named as in ./devices.nix; a name that is not a declared entity
# fails the build.
{ config, lib, ... }:
let
  slug = name: lib.toLower (lib.replaceStrings [ " " ] [ "_" ] name);

  offOnLeaving = {
    light = [
      "Master Bedroom Light"
      "Master Bedroom Bed Lamp"
      "Master Vanity"
      "Master Bathroom"
      "Guest Bathroom Main Light"
      "Guest Bathroom Second Light"
      "Upstairs Hallway Light"
      "Office Light"
      "Stair Light"
      "Entrance Hallway Light"
      "Living Room Lamp"
      "Living Room Lamp 2"
      "Kitchen Overhead Lights"
      "Kitchen Sink Light"
      "Laundry Room Light"
      "Back Porch Light"
    ];
    fan = [
      "Office Fan"
      "Living Room Fan"
      "Master Bedroom Fan"
    ];
  };

  evening = map (n: "light.${slug n}") [
    "Dining Room Light"
    "Living Room Light"
  ];

  leaving = lib.concatLists (
    lib.mapAttrsToList (domain: map (n: "${domain}.${slug n}")) offOnLeaving
  );

  # Every entity ID the reconciler declares, on a device or on its own.
  declared =
    lib.concatMap (d: map (e: e.entityId) d.entities) config.services.home-assistant-reconciler.devices
    ++ map (e: e.entityId) config.services.home-assistant-reconciler.entities;

  mode = "input_select.house_mode";
  away = "Away";
  # Vacation (./vacation.nix) turns the set off too; its evening is the
  # presence simulation's (./presence-simulation.nix), not the pair below.
  vacation = "Vacation";

  # As the front porch's (./automations.nix): 0 to 15 minutes, so the house
  # does not switch at the same minute every day.
  jitter = {
    delay.seconds = "{{ range(0, 901) | random }}";
  };

  stillAway = {
    condition = "state";
    entity_id = mode;
    state = away;
  };

  # Midnight to sunrise.
  afterMidnight = {
    condition = "sun";
    before = "sunrise";
  };
in
{
  services.home-assistant.config.automation = [
    {
      id = "away_loads_off";
      alias = "Away: lights and fans off on leaving";
      triggers = [
        {
          trigger = "state";
          entity_id = mode;
          to = [
            away
            vacation
          ];
        }
      ];
      actions = [
        { variables.targets = leaving; }
        # Updates the outer `targets` (Home Assistant 2025.4 and later).
        {
          "if" = [ afterMidnight ];
          "then" = [ { variables.targets = "{{ targets + ${builtins.toJSON evening} }}"; } ];
        }
        {
          variables.were_on = "{{ targets | select('is_state', 'on') | list }}";
        }
        {
          "if" = [
            {
              condition = "template";
              value_template = "{{ were_on | length > 0 }}";
            }
          ];
          "then" = [
            {
              action = "homeassistant.turn_off";
              target.entity_id = "{{ were_on }}";
              continue_on_error = true;
            }
            # Judged by the loads' states, not the commands' replies: a
            # failed command must not be reported as done.
            {
              wait_template = "{{ were_on | select('is_state', 'on') | list | length == 0 }}";
              timeout.minutes = 1;
              continue_on_timeout = true;
            }
            {
              variables.still_on = "{{ were_on | select('is_state', 'on') | list }}";
            }
            {
              action = "notify.mobile_app_iphone";
              data = {
                title = "{{ 'Turned off on leaving' if still_on | length == 0 else 'Not all turned off on leaving' }}";
                message = ''
                  {%- set done = were_on | reject('in', still_on) | list -%}
                  {%- if done %}Turned off: {{ done | map('state_attr', 'friendly_name') | join(', ') }}.{% endif -%}
                  {%- if done and still_on %} {% endif -%}
                  {%- if still_on %}Still on: {{ still_on | map('state_attr', 'friendly_name') | join(', ') }}.{% endif -%}'';
              };
              continue_on_error = true;
            }
          ];
        }
      ];
    }

    {
      id = "away_evening_lights_on";
      alias = "Away: evening lights on before sunset";
      triggers = [
        {
          trigger = "sun";
          event = "sunset";
          offset = "-00:30:00";
        }
      ];
      conditions = [ stillAway ];
      actions = [
        jitter
        # Checked again: arriving during the delay leaves them alone.
        stillAway
        {
          action = "light.turn_on";
          target.entity_id = evening;
        }
      ];
    }

    {
      id = "away_evening_lights_off";
      alias = "Away: evening lights off after midnight";
      triggers = [
        {
          trigger = "time";
          at = "00:00:00";
        }
        # Home Assistant down at midnight would leave them on all night.
        {
          trigger = "homeassistant";
          event = "start";
        }
        # Not yet reported at start (Z-Wave is still connecting), so the
        # start trigger found neither on: checked again once one reports on.
        {
          trigger = "state";
          entity_id = evening;
          from = [
            "unavailable"
            "unknown"
          ];
          to = "on";
        }
      ];
      conditions = [
        stillAway
        afterMidnight
        {
          condition = "template";
          value_template = "{{ ${builtins.toJSON evening} | select('is_state', 'on') | list | length > 0 }}";
        }
      ];
      actions = [
        jitter
        # Checked again: the delay can run past arriving, or past sunrise.
        stillAway
        afterMidnight
        {
          action = "light.turn_off";
          target.entity_id = evening;
        }
      ];
    }
  ];

  assertions = [
    {
      assertion = lib.all (e: lib.elem e declared) (leaving ++ evening);
      message = "corehub away.nix: ${
        toString (lib.subtractLists declared (leaving ++ evening))
      } not declared in devices.nix.";
    }
    {
      assertion = lib.intersectLists leaving evening == [ ];
      message = "corehub away.nix: a light is both turned off on leaving and kept as an evening light.";
    }
  ];
}
