# The Systems tab of the Home dashboard (./default.nix): the fleet's firing
# alerts, batteries, the Z-Wave network, updates, the printer and backups.
#
# Mostly what needs attention rather than everything: lists are filters
# (auto-entities), not inventories, so a new device shows up by itself, and
# a list with nothing in it says so instead.
let
  # A filtered list, or a line saying all is well when it is empty.
  attention =
    {
      title,
      include,
      exclude ? [ ],
      sort ? {
        method = "state";
      },
      allWell,
    }:
    {
      type = "custom:auto-entities";
      card = {
        type = "entities";
        inherit title;
        state_color = true;
      };
      filter = { inherit include exclude; };
      inherit sort;
      "else" = {
        type = "markdown";
        content = "**${title}:** ${allWell}";
      };
      grid_options.columns = "full";
    };

  tile = entity: name: {
    type = "tile";
    inherit entity name;
  };

  heading = text: icon: {
    type = "heading";
    heading = text;
    inherit icon;
  };

  # sensor.firing_alerts (../fleet-alerts.nix), newest first.
  fleetAlerts = ''
    {%- set alerts = state_attr('sensor.firing_alerts', 'alerts') or [] -%}
    {%- if not has_value('sensor.firing_alerts') -%}
    **Alert feed unavailable:** Alertmanager could not be read.
    {%- elif alerts | length == 0 -%}
    **Nothing firing.**
    {%- else -%}
    | Alert | Severity | Where | Since |
    |:--|:--|:--|--:|
    {% for a in alerts -%}
    | **{{ a.name }}**<br>{{ a.summary }} | {{ a.severity }} | {{ a.instance }} | {{ relative_time(as_datetime(a.since)) }} |
    {% endfor -%}
    {%- endif %}

    [All alerts in Karma](https://karma.int.fredsystems.org/)
  '';
in
{
  view = {
    title = "Systems";
    path = "systems";
    icon = "mdi:server-network";
    type = "sections";
    max_columns = 4;
    sections = [
      {
        type = "grid";
        column_span = 4;
        cards = [
          (heading "Fleet alerts" "mdi:alert-circle")
          {
            type = "markdown";
            content = fleetAlerts;
            grid_options.columns = "full";
          }
        ];
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          (heading "Batteries" "mdi:battery-heart-variant")
          {
            type = "custom:auto-entities";
            card = {
              type = "entities";
              title = "Battery levels";
              state_color = true;
            };
            filter = {
              include = [
                {
                  domain = "sensor";
                  attributes = {
                    device_class = "battery";
                    unit_of_measurement = "%";
                  };
                }
              ];
              # The phone's battery is not the house's concern.
              exclude = [ { integration = "mobile_app"; } ];
            };
            sort = {
              method = "state";
              numeric = true;
            };
            grid_options.columns = "full";
          }
          # Alarm.com reports a level (High, Medium, Low, Critical) per
          # sensor, not a percentage.
          (attention {
            title = "Alarm.com batteries";
            include = [ { entity_id = "sensor.*_battery_status"; } ];
            exclude = [
              { state = "High"; }
              { state = "None"; }
            ];
            allWell = "all high.";
          })
        ];
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          (heading "Z-Wave" "mdi:z-wave")
          (attention {
            title = "Not responding";
            include = [
              {
                entity_id = "sensor.node_*_node_status";
                state = "dead";
              }
            ];
            allWell = "every device is responding.";
          })
          (heading "Updates" "mdi:update")
          (attention {
            title = "Updates available";
            include = [
              {
                domain = "update";
                state = "on";
              }
            ];
            sort.method = "name";
            allWell = "everything is up to date.";
          })
        ];
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          (heading "Printer" "mdi:printer")
          (tile "sensor.printer_status" "Status")
          (tile "sensor.printer_toner" "Toner")
          (tile "sensor.printer_drum_life" "Drum life")
          (tile "sensor.printer_drum_pages_left" "Drum pages left")
          (tile "sensor.printer_total_pages" "Pages printed")
          (attention {
            title = "Printer problems";
            include =
              map
                (e: {
                  entity_id = "binary_sensor.printer_${e}";
                  state = "on";
                })
                [
                  "door_open"
                  "low_toner"
                  "no_toner"
                  "no_paper"
                  "paper_jam"
                ];
            allWell = "none.";
          })
        ];
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          (heading "Backups" "mdi:backup-restore")
          (tile "sensor.backup_last_successful_automatic_backup" "Last backup")
          (tile "sensor.backup_next_scheduled_automatic_backup" "Next backup")
          (tile "sensor.backup_backup_manager_state" "State")
          (tile "sensor.backup_last_successful_automatic_backup_size" "Size")
        ];
      }
    ];
  };
}
