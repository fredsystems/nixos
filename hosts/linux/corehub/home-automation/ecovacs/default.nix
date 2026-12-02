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
# are disabled. Settings the integration disables itself stay disabled.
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
      pythonOverrides = [
        (_: prev: {
          deebot-client = prev.deebot-client.overridePythonAttrs (old: {
            patches = (old.patches or [ ]) ++ [ ./deebot-client-login2.patch ];
          });
        })
      ];
      patches = [ ./home-assistant-ecovacs-password.patch ];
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
