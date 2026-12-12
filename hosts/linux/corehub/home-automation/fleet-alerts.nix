# The fleet's firing Prometheus alerts in Home Assistant (owner,
# 2026-11-28), for the dashboard: a chip on the Home tab while any fire, and
# the list on the Systems tab (./dashboard).
#
# sensor.firing_alerts: from corehub's own Alertmanager, what is actually
# alerting (not silenced, not inhibited), with the always-firing Watchdog and
# anything else of severity "none" left out; the count, and each alert's
# name, severity, instance, summary and start. The reverse of ./monitoring.nix,
# which feeds Home Assistant's device health to Prometheus.
{ lib, pkgs, ... }:
let
  alertmanager = "http://127.0.0.1:9093/api/v2/alerts?active=true&silenced=false&inhibited=false";

  trim = pkgs.writeText "firing-alerts.jq" ''
    [.[] | select((.labels.severity // "") != "none")
      | {
          name: .labels.alertname,
          severity: (.labels.severity // ""),
          instance: (.labels.instance // .labels.host // .labels.job // ""),
          summary: (.annotations.summary // ""),
          since: .startsAt
        }
    ] | sort_by(.since) | reverse
    | { count: length, alerts: . }
  '';

  # writeShellApplication for pipefail: without it the pipeline's status is
  # jq's, and jq exits 0 on the empty input a failed curl leaves, so Home
  # Assistant got a "successful" empty reading instead of marking the sensor
  # unavailable.
  firing = pkgs.writeShellApplication {
    name = "firing-alerts";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      curl -sf -m 5 '${alertmanager}' | jq -c -f ${trim}
    '';
  };
in
{
  services.home-assistant.extraComponents = [ "command_line" ];

  services.home-assistant.config.command_line = [
    {
      sensor = {
        name = "Firing alerts";
        unique_id = "firing_alerts";
        command = lib.getExe firing;
        value_template = "{{ value_json.count }}";
        # A failed command leaves `value` None, which on its own renders
        # "unknown" while the entity still counts as available.
        availability = "{{ value is not none and value != '' }}";
        json_attributes = [ "alerts" ];
        unit_of_measurement = "alerts";
        state_class = "measurement";
        icon = "mdi:alert-circle";
        scan_interval = 30;
      };
    }
  ];
}
