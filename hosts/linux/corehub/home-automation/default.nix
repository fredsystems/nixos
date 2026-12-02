# The house's automation hub. agent-docs/plans/PLAN_06_HOME_ASSISTANT.md.
{
  imports = [
    ./unstable.nix
    ./mosquitto.nix
    ./zwave-js.nix
    ./home-assistant.nix
    ./devices.nix
    ./homekit.nix
    ./automations.nix
    ./house-mode.nix
    ./dashboard
    ./cameras.nix
    ./monitoring.nix
    ./energy.nix
    ./climate.nix
    ./media.nix
    ./tuya.nix
    ./reolink.nix
    ./printer.nix
    ./discovery.nix
    ./aviation.nix
    ./fleet-alerts.nix
    ./alarmdotcom
    ./myq
    ./ecovacs
  ];
}
