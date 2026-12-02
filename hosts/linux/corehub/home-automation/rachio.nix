# The Rachio sprinkler controller (owner, 2026-12-02), through the official
# rachio integration, signed in with the account's API key (app.rach.io >
# Settings > Get API Key).
#
# A controller's zones, schedules, standby and rain delay never poll: each
# reads its state once at startup and then only from Rachio's webhook. The
# integration registers that webhook through Home Assistant Cloud, which is
# subscribed here, so Rachio reaches it through Nabu Casa and nothing on the
# LAN is exposed. Without Home Assistant Cloud it would register
# external_url, which is LAN-only, and the states would go stale.
#
# Naming and placing its zones needs their device IDs, known only once the
# entry exists, so they are declared here after that.
{ config, ... }:
let
  reconciler = [ "home-assistant-reconciler.service" ];
in
{
  services.home-assistant.extraComponents = [ "rachio" ];

  services.home-assistant-reconciler = {
    secrets.rachio-api-key = config.sops.secrets."home-assistant/rachio/api_key".path;

    integrations.rachio.steps.user.api_key._secret = "rachio-api-key";
  };

  sops.secrets."home-assistant/rachio/api_key".restartUnits = reconciler;
}
