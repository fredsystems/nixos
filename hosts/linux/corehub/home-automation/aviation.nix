# The house's own aviation feeds in Home Assistant (owner, 2026-11-28), for
# the dashboard's Aviation tab (./dashboard/aviation.nix).
#
# sensor.aircraft_overhead: from adsbhub's ultrafeeder (readsb), the number
# of aircraft with a position in the last minute, and the ten nearest within
# 50 nm. aircraft.json is about 75 KB and lists oceanic ADS-C tracks
# thousands of miles off, far more than Home Assistant should hold in an
# entity (its recorder refuses attributes over 16 KB), so it is trimmed here
# with jq; distances and bearings are readsb's own, from the receiver.
{ lib, pkgs, ... }:
let
  # adsbhub, where the SDRs and ultrafeeder run (../configuration.nix).
  aircraftJson = "http://192.168.31.206:8080/data/aircraft.json";

  trim = pkgs.writeText "aircraft-overhead.jq" ''
    [.aircraft[] | select(.lat != null and (.seen_pos // 999) < 60)] as $live
    | {
        count: ($live | length),
        nearby: [
          $live[]
          | select(.r_dst != null and .r_dst < 50)
          | {
              flight: ((.flight // "") | gsub(" "; "")),
              reg: (.r // ""),
              type: (.t // ""),
              desc: (.desc // ""),
              alt: .alt_baro,
              gs: (.gs // null),
              dist: ((.r_dst * 10 | round) / 10),
              dir: ((.r_dir // 0) | round)
            }
        ] | sort_by(.dist) | .[:10]
      }
  '';

  # writeShellApplication for pipefail: without it the pipeline's status is
  # jq's, and jq exits 0 on the empty input a failed curl leaves, so Home
  # Assistant got a "successful" empty reading instead of marking the sensor
  # unavailable.
  overhead = pkgs.writeShellApplication {
    name = "aircraft-overhead";
    runtimeInputs = [
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      curl -sf -m 5 '${aircraftJson}' | jq -c -f ${trim}
    '';
  };
in
{
  services.home-assistant = {
    extraComponents = [ "command_line" ];

    config.command_line = [
      {
        sensor = {
          name = "Aircraft overhead";
          unique_id = "aircraft_overhead";
          command = lib.getExe overhead;
          value_template = "{{ value_json.count }}";
          # A failed command leaves `value` None, which on its own renders
          # "unknown" while the entity still counts as available.
          availability = "{{ value is not none and value != '' }}";
          json_attributes = [ "nearby" ];
          unit_of_measurement = "aircraft";
          state_class = "measurement";
          icon = "mdi:airplane";
          scan_interval = 15;
        };
      }
    ];
  };
}
