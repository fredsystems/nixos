# The Ecovacs robot vacuum, a DEEBOT X8 PRO OMNI named Elaine (owner,
# 2026-12-02), through the official ecovacs integration, over Ecovacs'
# cloud.
#
# The entry is created by hand, once, in Settings > Devices & Services
# (Cloud, then the Ecovacs account's email, password and country): Ecovacs
# asks a new client to confirm its sign-in with a code sent by email, which
# the reconciler cannot answer. The entry then keeps the account's tokens and
# its verified client ID in .storage and Home Assistant's backups.
# keepDomains stops the reconciler pruning it as undeclared.
#
# In the Living Room (owner, 2026-12-02), keeping the vacuum, its station and
# consumables, the map and the last job; relocate and the lifetime totals
# are disabled. Settings the integration disables itself stay disabled,
# except the work mode, clean count and error, which the daily clean below
# needs.
let
  # The vacuum's Ecovacs device ID, its device identifier.
  did = "d81f6532-4c57-45ec-b163-b27a4b89627a";

  # Entities by their unique ID <did>_<key>, as <domain>.elaine_<suffix>.
  e = domain: key: suffix: {
    inherit domain;
    uniqueId = "${did}_${key}";
    entityId = "${domain}.elaine_${suffix}";
  };

  lifespan = part: e "sensor" "lifespan_${part}" "${part}_lifespan";

  vacuum = "vacuum.elaine";
  workMode = "select.elaine_work_mode";
  onVacation = "is_state('input_select.house_mode', 'Vacation')";

  entities = [
    {
      domain = "vacuum";
      uniqueId = "${did}_vacuum";
      entityId = "vacuum.elaine";
      nameFromDevice = true;
    }
    (e "sensor" "battery_level" "battery")
    (e "sensor" "station_state" "station_state")
    (e "binary_sensor" "water_mop_attached" "mop_attached")
    (e "image" "map" "map")
    (e "select" "active_map" "active_map")
    (e "event" "stats_report" "last_job")
    (e "sensor" "stats_area" "area_cleaned")
    (e "sensor" "stats_time" "cleaning_duration")
    (e "button" "station_action_empty_dustbin" "empty_dustbin")
    (e "switch" "auto_empty" "auto_empty")
    (e "select" "auto_empty" "auto_empty_frequency")
    (e "number" "water_amount" "water_flow_level")
    # Disabled by the integration by default, so enabled here: the daily
    # clean below sets the first two, and pushes the third (Plan 15).
    (e "select" "work_mode" "work_mode" // { enable = true; })
    (e "number" "clean_count" "clean_count" // { enable = true; })
    (e "sensor" "error" "error" // { enable = true; })
    (e "sensor" "lifespan_brush" "main_brush_lifespan")
    (lifespan "side_brush")
    (lifespan "filter")
    (lifespan "hand_filter")
    (lifespan "cleaning_solution")
    (lifespan "sewage_box")
    (lifespan "unit_care")
  ];
in
{
  services = {
    home-assistant = {
      extraComponents = [ "ecovacs" ];

      # FIXME(deebot-client-1920-ecovacs-login2): WORKAROUND, not a fix.
      # Around 2026-11-26 Ecovacs stopped accepting the email verification
      # deebot-client 18.7.0 asks a new client for (sendEmailVerifyCode with
      # EMAIL_VERIFY_DEVICE answers 0003 "Parameter error"), so signing in
      # failed with "Unexpected error"
      # (https://github.com/home-assistant/core/issues/194725). Upstream's fix,
      # https://github.com/DeebotUniverse/client.py/pull/1920, signs in as the
      # app does (v2 login2, then loginByRiskVerify with the emailed code),
      # and needs the plain password, which Home Assistant's two callers are
      # patched to pass. Delete both patches, and this block, once the
      # unstable channel's Home Assistant ships a fix; tracked in
      # .github/tracked-upstream-fixes.json and
      # .github/workflows/track-upstream-fixes.yaml.
      #
      # deebot-client-login2.patch tracks the pinned deebot-client, so a
      # version bump can break it: 18.9.0 reworked the public key handling
      # (RsaPublicKey/encrypt_pkcs1v15 -> PublicKey/encrypt, for EC keys),
      # which left the hunk renaming __encrypt_account to __encrypt
      # rejected. Rebase by applying the patch to the new source, fixing
      # the .rej by hand, and regenerating it with `git diff`; the package
      # build runs deebot-client's own test suite, including the cases
      # this patch adds, so a successful build is the check.
      pythonOverrides = [
        (_: prev: {
          deebot-client = prev.deebot-client.overridePythonAttrs (old: {
            patches = (old.patches or [ ]) ++ [ ./deebot-client-login2.patch ];
          });
        })
      ];
      patches = [ ./home-assistant-ecovacs-password.patch ];

      # The daily clean. Home Assistant owns the schedule: the integration
      # cannot read or change the Ecovacs app's, so the app's is turned off
      # (agent-docs/plans/PLAN_15_VACATION_MODE.md, owner 2026-12-18).
      #
      # At 09:00, vacuum and mop: one pass Monday to Saturday, two on Sunday.
      # On Vacation, vacuum only, one pass: the cat is alone with it, and a
      # mop that sits wet for days smells. On the day the owner is back
      # (./vacation.nix's input_datetime.vacation_return), if he is back
      # after 10:00, the normal vacuum and mop instead.
      config.automation = [
        {
          id = "vacuum_daily_clean";
          alias = "Vacuum: daily clean";
          triggers = [
            {
              trigger = "time";
              at = "09:00:00";
            }
          ];
          conditions = [
            {
              condition = "state";
              entity_id = vacuum;
              state = [
                "docked"
                "idle"
              ];
            }
          ];
          actions = [
            {
              variables = {
                back_today = ''
                  {%- set r = states('input_datetime.vacation_return') -%}
                  {{ r[:10] == now().strftime('%Y-%m-%d') and r[11:16] >= '10:00' }}'';
                mop = "{{ not (${onVacation}) or back_today }}";
                work_mode = "{{ 'vacuum_and_mop' if mop else 'vacuum' }}";
                passes = "{{ 2 if mop and now().isoweekday() == 7 else 1 }}";
              };
            }
            # The options are the model's; one it lacks would otherwise
            # fail the action and leave the house uncleaned without a word.
            {
              "if" = [
                {
                  condition = "template";
                  value_template = "{{ work_mode not in (state_attr('${workMode}', 'options') or []) }}";
                }
              ];
              "then" = [
                {
                  action = "notify.mobile_app_iphone";
                  data = {
                    title = "Vacuum did not start";
                    message = "Elaine has no work mode {{ work_mode }} (it offers {{ state_attr('${workMode}', 'options') }}), so today's clean was skipped.";
                  };
                  continue_on_error = true;
                }
                { stop = "No such work mode"; }
              ];
            }
            {
              action = "select.select_option";
              target.entity_id = workMode;
              data.option = "{{ work_mode }}";
            }
            {
              action = "number.set_value";
              target.entity_id = "number.elaine_clean_count";
              data.value = "{{ passes }}";
            }
            {
              action = "vacuum.start";
              target.entity_id = vacuum;
            }
          ];
        }

        # Nobody is home to free it on Vacation. Its error sensor is 0 when
        # there is none.
        {
          id = "vacuum_error_on_vacation";
          alias = "Vacuum: push an error while on Vacation";
          triggers = [
            {
              trigger = "state";
              entity_id = "sensor.elaine_error";
            }
          ];
          conditions = [
            {
              condition = "template";
              value_template = "{{ ${onVacation} and trigger.to_state.state not in ['0', 'unknown', 'unavailable'] }}";
            }
          ];
          actions = [
            {
              action = "notify.mobile_app_iphone";
              data = {
                title = "Vacuum error";
                message = "Elaine reports error {{ trigger.to_state.state }}: {{ state_attr('sensor.elaine_error', 'description') or 'no description' }}. It is {{ states('${vacuum}') }}.";
              };
              continue_on_error = true;
            }
          ];
        }
      ];
    };

    home-assistant-reconciler = {
      keepDomains = [ "ecovacs" ];

      devices = [
        {
          identifier = [
            "ecovacs"
            did
          ];
          name = "Elaine";
          area = "Living Room";
          inherit entities;
          keepEntities = map (x: x.entityId) entities;
        }
      ];
    };
  };
}
