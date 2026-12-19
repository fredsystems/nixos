# Presence simulation: on Vacation the indoor lights act out a day like the
# owner's own (agent-docs/plans/PLAN_15_VACATION_MODE.md, 15.7), modelled on
# his light history of 2026-12-08 to 2026-12-18 and confirmed by him.
#
# sensor.presence_simulation_plan holds today's plan: its state is the date,
# its `events` attribute a list of {m, on, off}, m being minutes after
# midnight, sorted. It is drawn shortly after midnight, and again at start
# only if the one restored is not today's, so a restart does not reshuffle
# the day. Each phase is a window drawn at random, the wake and Good Night
# windows wider than the history (owner, 2026-12-18), so no two days match.
#
# presence_simulation_apply, every minute while on Vacation, works out from
# the events up to now which of the lights should be on, and switches the
# ones that are not as they should be. It reconciles state rather than
# replaying events, so a restart, a missed minute or a light that did not
# answer is corrected at the next minute. On Vacation the simulation owns
# these lights: one switched by hand changes back within a minute.
#
# The Front Porch Light (its own schedule), the Front Door Floodlight and the
# Server Room Light are never touched. flake/dev/checks.nix's
# presence-simulation check draws the plan for every weekday many times and
# checks the day it describes.
{ config, lib, ... }:
let
  slug = name: lib.toLower (lib.replaceStrings [ " " ] [ "_" ] name);
  lights = map (n: "light.${slug n}");

  # The Good Morning set (./automations.nix), as it is in the history.
  morning = lights [
    "Master Bedroom Light"
    "Master Bedroom Bed Lamp"
    "Master Vanity"
    "Living Room Light"
    "Living Room Lamp"
    "Living Room Lamp 2"
    "Kitchen Overhead Lights"
    "Kitchen Sink Light"
    "Dining Room Light"
    "Upstairs Hallway Light"
  ];
  suite = lights [
    "Master Bedroom Light"
    "Master Bedroom Bed Lamp"
    "Master Vanity"
    "Master Bathroom"
  ];
  living = lights [
    "Living Room Light"
    "Living Room Lamp"
    "Kitchen Overhead Lights"
    "Dining Room Light"
  ];
  # What goes off downstairs on a Saturday morning, the upstairs hall with it.
  downstairs =
    living
    ++ lights [
      "Living Room Lamp 2"
      "Upstairs Hallway Light"
    ];
  bath = lights [ "Master Bathroom" ];
  office = lights [ "Office Light" ];
  entrance = lights [ "Entrance Hallway Light" ];
  laundry = lights [ "Laundry Room Light" ];
  porch = lights [ "Back Porch Light" ];
  bedLamp = lights [ "Master Bedroom Bed Lamp" ];

  all = lib.unique (morning ++ suite ++ office ++ entrance ++ laundry ++ porch);

  # Minutes after midnight, from "HH:MM".
  minutes =
    hm:
    let
      parts = lib.splitString ":" hm;
    in
    lib.toIntBase10 (lib.elemAt parts 0) * 60 + lib.toIntBase10 (lib.elemAt parts 1);

  # A uniformly random number of minutes, a to b inclusive; times as "HH:MM",
  # durations as integers.
  toMin = x: if lib.isString x then minutes x else x;
  r = a: b: "(range(${toString (toMin a)}, ${toString (toMin b + 1)}) | random)";

  # Appends an event at minute expression `at`.
  ev =
    at: on: off:
    "{%- set ns.ev = ns.ev + [{'m': ${at}, 'on': ${builtins.toJSON on}, 'off': ${builtins.toJSON off}}] -%}";

  # Happens with probability p percent.
  chance = p: body: "{%- if (range(100) | random) < ${toString p} -%}${body}{%- endif -%}";

  # The dog's back porch trips, one or two of 2-3 minutes each. The dogs are
  # away, but the porch light is seen from outside.
  porchTrips = ''
    {%- for _ in range(range(1, 3) | random) -%}
    {%- set t = ${r "17:00" "19:30"} -%}
    ${ev "t" porch [ ]}
    ${ev "t + ${r 2 3}" [ ] porch}
    {%- endfor -%}'';

  # A light on in bed for a few minutes.
  nightBlip =
    p:
    chance p ''
      {%- set b = ${r "21:45" "22:30"} -%}
      ${ev "b" bedLamp [ ]}
      ${ev "b + ${r 5 15}" [ ] bedLamp}'';

  # The weekend morning: up later on some days, the office on soon after.
  weekendMorning = ''
    {%- set w = ${r "04:40" "06:15"} -%}
    ${ev "w" morning [ ]}
    ${ev "w + ${r 3 6}" bath [ ]}
    ${ev "w + ${r 5 10}" office [ ]}'';

  # A load on for 60-180 minutes, starting in a window.
  laundryLoad =
    p:
    chance p ''
      {%- set l = ${r "15:30" "17:00"} -%}
      ${ev "l" laundry [ ]}
      ${ev "l + ${r 60 180}" [ ] laundry}'';

  plan = ''
    {%- set ns = namespace(ev=[]) -%}
    {%- set dow = now().isoweekday() -%}
    {%- if dow <= 5 -%}
    {%- set w = ${r "04:45" "05:30"} -%}
    ${ev "w" morning [ ]}
    ${ev "w + ${r 3 6}" bath [ ]}
    ${ev "w + ${r 35 55}" [ ] all}
    {%- set ret = ${r "14:30" "15:15"} -%}
    ${ev "ret" (living ++ entrance) [ ]}
    ${ev "ret + ${r 2 5}" suite [ ]}
    ${ev "ret + ${r 10 60}" [ ] entrance}
    ${chance 70 ''
      {%- set o = ret + ${r 10 30} -%}
      ${ev "o" office [ ]}
      ${ev "o + ${r 60 240}" [ ] office}''}
    ${porchTrips}
    {%- set gn = ${r "19:45" "21:45"} if dow == 5 else ${r "19:00" "20:45"} -%}
    ${ev "gn" [ ] all}
    ${nightBlip 15}
    {%- elif dow == 6 -%}
    ${weekendMorning}
    ${ev (r "09:45" "10:45") [ ] downstairs}
    ${laundryLoad 40}
    ${ev (r "16:45" "17:30") living [ ]}
    ${porchTrips}
    ${ev (r "20:30" "22:30") [ ] all}
    {%- else -%}
    ${weekendMorning}
    ${ev (r "12:30" "14:00") [ ] (lib.subtractLists suite all)}
    {%- set a = ${r "14:00" "15:00"} -%}
    ${ev "a" living [ ]}
    ${ev "a + ${r 0 10}" office [ ]}
    ${ev (r "16:30" "18:00") [ ] office}
    ${laundryLoad 50}
    ${porchTrips}
    ${ev (r "19:15" "21:00") [ ] all}
    ${nightBlip 30}
    {%- endif -%}
    {{ ns.ev | sort(attribute='m') | list }}'';

  # Which of the lights the plan has on at minute `m`, from `events`.
  expected = ''
    {%- set ns = namespace(on=[]) -%}
    {%- for e in events if e.m <= m -%}
    {%- set ns.on = (ns.on | reject('in', e.off) | list) + (e.on | reject('in', ns.on) | list) -%}
    {%- endfor -%}
    {{ ns.on }}'';

  planSensor = "sensor.presence_simulation_plan";
  mode = "input_select.house_mode";

  # Every entity ID the reconciler declares, on a device or on its own.
  declared =
    lib.concatMap (d: map (e: e.entityId) d.entities) config.services.home-assistant-reconciler.devices
    ++ map (e: e.entityId) config.services.home-assistant-reconciler.entities;

  never = lights [
    "Front Porch Light"
    "Front Door Floodlight"
    "Server Room Light"
  ];
in
{
  # Read by flake/dev/checks.nix's presence-simulation check.
  options.homeAutomation.presenceSimulation = lib.mkOption {
    type = lib.types.attrs;
    internal = true;
    readOnly = true;
    default = {
      inherit plan expected all;
    };
    description = "The plan and expected-state templates and the lights they use, for the presence-simulation check.";
  };

  config = {
    services.home-assistant.config = {
      template = [
        {
          triggers = [
            {
              trigger = "time";
              at = "00:00:30";
            }
            {
              trigger = "homeassistant";
              event = "start";
            }
          ];
          sensor = [
            {
              name = "Presence simulation plan";
              unique_id = "presence_simulation_plan";
              icon = "mdi:lightbulb-auto";
              state = "{{ now().date().isoformat() }}";
              # Today's restored plan is kept; any other is drawn afresh.
              attributes.events = ''
                {%- if this.state == now().date().isoformat() and this.attributes.events is defined -%}
                {{ this.attributes.events }}
                {%- else -%}
                ${plan}
                {%- endif -%}'';
            }
          ];
        }
      ];

      automation = [
        {
          id = "presence_simulation_apply";
          alias = "Presence simulation: lights as today's plan has them";
          mode = "single";
          max_exceeded = "silent";
          triggers = [
            {
              trigger = "time_pattern";
              minutes = "/1";
            }
            {
              trigger = "state";
              entity_id = mode;
              to = "Vacation";
            }
          ];
          conditions = [
            {
              condition = "state";
              entity_id = mode;
              state = "Vacation";
            }
            # Today's plan, not yesterday's in the half minute after midnight.
            {
              condition = "template";
              value_template = "{{ is_state('${planSensor}', now().date().isoformat()) }}";
            }
          ];
          actions = [
            {
              variables = {
                events = "{{ state_attr('${planSensor}', 'events') or [] }}";
                m = "{{ now().hour * 60 + now().minute }}";
              };
            }
            { variables.want = expected; }
            {
              variables = {
                turn_on = "{{ want | select('is_state', 'off') | list }}";
                turn_off = "{{ ${builtins.toJSON all} | reject('in', want) | select('is_state', 'on') | list }}";
              };
            }
            {
              "if" = [
                {
                  condition = "template";
                  value_template = "{{ turn_on | length > 0 }}";
                }
              ];
              "then" = [
                {
                  action = "light.turn_on";
                  target.entity_id = "{{ turn_on }}";
                  continue_on_error = true;
                }
              ];
            }
            {
              "if" = [
                {
                  condition = "template";
                  value_template = "{{ turn_off | length > 0 }}";
                }
              ];
              "then" = [
                {
                  action = "light.turn_off";
                  target.entity_id = "{{ turn_off }}";
                  continue_on_error = true;
                }
              ];
            }
          ];
        }
      ];
    };

    assertions = [
      {
        assertion = lib.all (e: lib.elem e declared) all;
        message = "corehub presence-simulation.nix: ${toString (lib.subtractLists declared all)} not declared in devices.nix.";
      }
      {
        assertion = lib.intersectLists never all == [ ];
        message = "corehub presence-simulation.nix: the simulation must not touch ${toString (lib.intersectLists never all)}.";
      }
    ];
  };
}
