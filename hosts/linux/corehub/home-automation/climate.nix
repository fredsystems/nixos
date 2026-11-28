# The ecobee thermostat (owner, 2026-11-28), through the official ecobee
# integration. Since Home Assistant 2026.3 it signs in with the ecobee.com
# account's email and password, no developer API key; the account has no
# MFA, so the reconciler creates the entry from sops, as for Sense
# (./energy.nix). If MFA is ever turned on, the flow's `mfa` step asks for a
# code and the reconciler fails the run saying so.
{ config, ... }:
let
  reconciler = [ "home-assistant-reconciler.service" ];
in
{
  services.home-assistant.extraComponents = [ "ecobee" ];

  services.home-assistant-reconciler = {
    secrets = {
      ecobee-email = config.sops.secrets."home-assistant/ecobee/email".path;
      ecobee-password = config.sops.secrets."home-assistant/ecobee/password".path;
    };

    # No api_key: that selects the old developer-key flow.
    integrations.ecobee.steps.user = {
      username._secret = "ecobee-email";
      password._secret = "ecobee-password";
    };
  };

  sops.secrets = {
    "home-assistant/ecobee/email".restartUnits = reconciler;
    "home-assistant/ecobee/password".restartUnits = reconciler;
  };
}
