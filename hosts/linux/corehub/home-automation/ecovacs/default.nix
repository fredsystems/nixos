# The Ecovacs robot vacuum (owner, 2026-12-02), through the official ecovacs
# integration, over Ecovacs' cloud.
#
# The entry is created by hand, once, in Settings > Devices & Services
# (Cloud, then the Ecovacs account's email, password and country): Ecovacs
# asks a new client to confirm its sign-in with a code sent by email, which
# the reconciler cannot answer. The entry then keeps the account's tokens and
# its verified client ID in .storage and Home Assistant's backups.
# keepDomains stops the reconciler pruning it as undeclared.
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

    home-assistant-reconciler.keepDomains = [ "ecovacs" ];
  };
}
