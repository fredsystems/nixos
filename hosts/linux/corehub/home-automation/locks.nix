# The deadbolts: which ones there are, and what they do on their own.
#
# Two Kwikset SmartCode 910s (./devices.nix): the front door, node 102, and
# the laundry room's exterior door, node 109. The list is derived from the
# Z-Wave device table rather than written here, so adding a third lock there
# is the whole change -- this module, ./automations.nix, ./vacation.nix and
# ./dashboard all read `homeAutomation.locks`.
#
# What happens by itself (owner, 2026-12-27):
#
# - Emptying the house locks every deadbolt. One automation covers both ways
#   in, because Vacation is reached through Away: ./house-mode.nix sets Away
#   5 minutes after the owner leaves the home zone, and ./vacation.nix's
#   start turns that into Vacation. Good Night locks them too, from
#   ./automations.nix, which is a separate occasion -- the house is occupied
#   and asleep.
#
# - Arriving home unlocks the laundry room door, and only that one. The front
#   door keeps its keypad; this is the door the owner comes back to with his
#   hands full. Deliberately narrow, and deliberately without the
#   `homeassistant: start` trigger its sibling in ./house-mode.nix carries: a
#   restart must never unlock a door, and only a real arrival -- the mode
#   being absent until this moment -- may.
{ config, lib, ... }:
let
  cfg = config.homeAutomation;

  mode = "input_select.house_mode";
  person = "person.fred";
  away = "Away";
  vacation = "Vacation";
  home = "Home";
  absent = [
    away
    vacation
  ];

  # The one lock an arrival unlocks. Named by entity ID rather than taken
  # from the list: this is a deliberate exception, not something a new lock
  # should join by default.
  unlockOnArrival = "lock.laundry_room_door";
in
{
  options.homeAutomation.locks = lib.mkOption {
    type = lib.types.listOf (
      lib.types.submodule {
        options = {
          entityId = lib.mkOption {
            type = lib.types.strMatching "lock\\.[a-z0-9_]+";
            description = "The lock's entity ID.";
          };
          label = lib.mkOption {
            type = lib.types.str;
            description = ''
              The door's own name, lower case, for a sentence such as "the
              laundry room door is unlocked".
            '';
          };
          nodeId = lib.mkOption {
            type = lib.types.ints.positive;
            description = ''
              The lock's Z-Wave node ID, for the things that talk to
              zwave-js-server rather than to Home Assistant.
            '';
          };
        };
      }
    );
    readOnly = true;
    description = ''
      Every deadbolt, derived from the Z-Wave device table in ./devices.nix.
      Read by the automations, the readiness check and the dashboard so that
      none of them names a lock directly.
    '';
  };

  imports = [ ../../../../modules/services/zwave-js-lock-codes ];

  config = {
    homeAutomation.locks =
      lib.concatMap
        (
          d:
          map (e: {
            inherit (e) entityId;
            label = lib.toLower d.name;
            # The reconciler matches a Z-Wave device by "<home id>-<node id>",
            # which is the only place the node ID appears once ./devices.nix has
            # built the table.
            nodeId = lib.toInt (lib.last (lib.splitString "-" (lib.last d.identifier)));
          }) (lib.filter (e: e.domain == "lock") d.entities)
        )
        (
          lib.filter (
            d: lib.head d.identifier == "zwave_js"
          ) config.services.home-assistant-reconciler.devices
        );

    assertions = [
      {
        assertion = lib.any (l: l.entityId == unlockOnArrival) cfg.locks;
        message = "corehub locks.nix: ${unlockOnArrival} is unlocked on arrival but is not a declared lock.";
      }
    ];

    # The codes that open the doors, as one declared list rather than as
    # whatever was typed into each keypad (owner, 2026-12-27). Every lock gets
    # the same codes, so removing one from the secret removes it from every
    # door. The codes live in the sops secret, never in the Nix store.
    #
    # prune is on, so the secret is the whole truth: a code on a lock that the
    # secret does not name is cleared. Safe to turn on here because the front
    # door's slot 1 was the only code in existence on either lock and it is in
    # the secret -- there is nothing for it to take away. Adding a code at a
    # keypad from now on will be undone on the next switch, which is the
    # point: there is one place access is granted.
    services.zwave-js-lock-codes = {
      enable = true;
      nodes = map (l: l.nodeId) cfg.locks;
      codesFile = config.sops.secrets."home-assistant/lock_codes".path;
      prune = true;
    };

    sops.secrets."home-assistant/lock_codes" = {
      sopsFile = ../../../../modules/secrets/home-automation/home-assistant.yaml;
      owner = "zwave-js-lock-codes";
      restartUnits = [ "zwave-js-lock-codes.service" ];
    };

    services.home-assistant.config.automation = [
      {
        id = "locks_lock_on_leaving";
        alias = "Locks: lock every deadbolt when the house empties";
        # single: the mode cannot become absent twice at once, and a second
        # trigger while the first still waits on the locks is nothing to
        # report.
        mode = "single";
        max_exceeded = "silent";
        triggers = [
          {
            trigger = "state";
            entity_id = mode;
            to = absent;
          }
        ];
        actions = [
          {
            action = "lock.lock";
            target.entity_id = map (l: l.entityId) cfg.locks;
            continue_on_error = true;
          }
          # Judged by the locks' own states, not by the commands' replies, as
          # ./away.nix judges its loads: a Z-Wave command that was accepted
          # is not a bolt that threw. A 910 takes a few seconds, and one out
          # of reach or with flat batteries takes forever.
          {
            wait_template = "{{ ${
              lib.concatMapStringsSep " and " (l: "is_state('${l.entityId}', 'locked')") cfg.locks
            } }}";
            timeout.minutes = 2;
            continue_on_timeout = true;
          }
          {
            "if" = [
              {
                condition = "template";
                value_template = "{{ not (${
                  lib.concatMapStringsSep " and " (l: "is_state('${l.entityId}', 'locked')") cfg.locks
                }) }}";
              }
            ];
            "then" = [
              {
                action = "notify.mobile_app_iphone";
                data = {
                  title = "Not all locked on leaving";
                  message = ''
                    {%- set problems = [] -%}
                    ${lib.concatMapStrings (
                      l:
                      "{%- if not is_state('${l.entityId}', 'locked') %}{% set problems = problems + ['the ${l.label} is ' ~ states('${l.entityId}')] %}{% endif -%}\n"
                    ) cfg.locks}
                    After 2 minutes {{ problems | join(', ') }}.'';
                  data.push.interruption-level = "time-sensitive";
                };
                continue_on_error = true;
              }
            ];
          }
        ];
      }

      {
        id = "locks_unlock_on_arrival";
        alias = "Locks: unlock the laundry room door on arriving home";
        mode = "single";
        max_exceeded = "silent";
        # The mode leaving an absent one, not person.fred becoming home.
        # Both say "he is back", but the two would be the same event: this
        # and ./house-mode.nix's house_mode_arrive would be triggered
        # together, in no defined order, and whichever ran second would find
        # the mode already changed. Keying on the transition house_mode_arrive
        # makes puts them in order, and the transition only happens on a real
        # arrival -- it needs the mode to have been absent until then, so a
        # flap in and out of the home zone cannot unlock anything.
        #
        # There is deliberately no homeassistant start trigger, unlike
        # house_mode_arrive's: a restart must never unlock a door.
        triggers = [
          {
            trigger = "state";
            entity_id = mode;
            from = absent;
            to = home;
          }
        ];
        conditions = [
          {
            condition = "state";
            entity_id = person;
            state = "home";
          }
        ];
        actions = [
          {
            action = "lock.unlock";
            target.entity_id = unlockOnArrival;
            continue_on_error = true;
          }
          {
            wait_template = "{{ is_state('${unlockOnArrival}', 'unlocked') }}";
            timeout.minutes = 1;
            continue_on_timeout = true;
          }
          {
            "if" = [
              {
                condition = "template";
                value_template = "{{ not is_state('${unlockOnArrival}', 'unlocked') }}";
              }
            ];
            "then" = [
              {
                action = "notify.mobile_app_iphone";
                data = {
                  title = "Laundry room door did not unlock";
                  message = "It is {{ states('${unlockOnArrival}') }} a minute after you arrived. Use the keypad.";
                };
                continue_on_error = true;
              }
            ];
          }
        ];
      }
    ];
  };
}
