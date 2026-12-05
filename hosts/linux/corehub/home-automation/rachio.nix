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
# The controller, a 1st-generation 8-zone, is "Home" in the Rachio app;
# here it is Sprinklers, in the Garage (owner, 2026-12-02). Every entity
# stays enabled, and none is listed in keepEntities, so a zone enabled in
# the app later is not disabled here.
{ config, ... }:
let
  reconciler = [ "home-assistant-reconciler.service" ];

  # The controller's Rachio ID; its entities' unique IDs start with it.
  controller = "c98b15ad-b265-445f-9ca6-6e3de062431b";

  e = domain: key: id: {
    inherit domain;
    uniqueId = "${controller}-${key}";
    entityId = "${domain}.sprinklers_${id}";
  };

  zone = uuid: id: e "switch" "zone-${uuid}" id;
in
{
  services.home-assistant.extraComponents = [ "rachio" ];

  services.home-assistant-reconciler = {
    secrets.rachio-api-key = config.sops.secrets."home-assistant/rachio/api_key".path;

    integrations.rachio.steps.user.api_key._secret = "rachio-api-key";

    devices = [
      {
        identifier = [
          "rachio"
          "V35142162"
        ];
        name = "Sprinklers";
        area = "Garage";
        entities = [
          (zone "9eb0d5cc-0199-4a26-a9e8-f0bb9826f922" "front_lawn")
          (zone "76577e53-aba9-4ad4-a7ae-4069adc85367" "back_lawn")
          (zone "af03db1e-5914-4c9a-9934-71c0f6361f62" "drippers")
          (e "switch" "schedule-1b0543bc-998b-4234-9ad7-ea3ef47cb675" "water_all_zones_schedule")
          (e "switch" "standby" "standby")
          (e "switch" "delay" "rain_delay")
          (e "binary_sensor" "rain_sensor" "rain")
          (e "binary_sensor" "online" "connectivity")
        ];
      }
    ];
  };

  sops.secrets."home-assistant/rachio/api_key" = {
    sopsFile = ../../../../modules/secrets/home-automation/home-assistant.yaml;
    restartUnits = reconciler;
  };
}
