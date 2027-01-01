# The Energy tab of the Home dashboard (./default.nix), from Sense
# (../energy.nix): the house's power now and over the day, what is drawing
# it, and daily use.
#
# Sense keeps learning devices, so "Running now" is not a list: it is every
# Sense power sensor above 5 W, biggest first (auto-entities), with the
# monitor's whole-house figures left out.
#
# The USB chargers (../anker_solix) are here rather than on Systems: what
# they report is power, and Sense cannot see them individually -- they are
# five of the loads inside its whole-house figure. Ports are a filter, not an
# inventory, for the same reason as "Running now": thirty ports across five
# chargers, of which a handful are ever delivering anything.
{ lib }:
let
  chargers = import ../anker_solix/chargers.nix lib;

  rack = lib.filterAttrs (_: c: c.role == "infrastructure") chargers;
in
{
  view = {
    title = "Energy";
    path = "energy";
    icon = "mdi:flash";
    type = "sections";
    max_columns = 4;
    sections = [
      {
        type = "grid";
        column_span = 2;
        cards = [
          {
            type = "heading";
            heading = "Now";
            icon = "mdi:home-lightning-bolt";
          }
          {
            type = "custom:mini-graph-card";
            name = "House";
            icon = "mdi:home-lightning-bolt";
            entities = [ { entity = "sensor.sense_6241_energy"; } ];
            hours_to_show = 24;
            points_per_hour = 4;
            line_width = 2;
            show = {
              fill = "fade";
              points = false;
            };
            grid_options.columns = "full";
          }
          {
            type = "tile";
            entity = "sensor.sense_6241_daily_energy";
            name = "Today";
          }
          {
            type = "tile";
            entity = "sensor.sense_6241_monthly_energy";
            name = "This month";
          }
          {
            type = "tile";
            entity = "sensor.sense_6241_l1_voltage";
            name = "Leg 1";
          }
          {
            type = "tile";
            entity = "sensor.sense_6241_l2_voltage";
            name = "Leg 2";
          }
        ];
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          {
            type = "heading";
            heading = "Running now";
            icon = "mdi:power-plug";
          }
          {
            type = "custom:auto-entities";
            card = {
              type = "entities";
              state_color = true;
            };
            filter = {
              include = [
                {
                  integration = "sense";
                  domain = "sensor";
                  attributes.unit_of_measurement = "W";
                  state = "> 5";
                }
              ];
              exclude = [
                { entity_id = "sensor.sense_*"; }
              ];
            };
            sort = {
              method = "state";
              numeric = true;
              reverse = true;
            };
            grid_options.columns = "full";
          }
        ];
      }
      {
        type = "grid";
        column_span = 4;
        cards = [
          {
            type = "heading";
            heading = "Daily use";
            icon = "mdi:chart-bar";
          }
          # Sense's daily figure is a total (state_class total, reset each
          # midnight), whose statistics are a running sum: a day's change
          # is that day's use. It has no max statistic.
          {
            type = "statistics-graph";
            entities = [ "sensor.sense_6241_daily_energy" ];
            stat_types = [ "change" ];
            period = "day";
            days_to_show = 30;
            chart_type = "bar";
            grid_options.columns = "full";
          }
        ];
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          {
            type = "heading";
            heading = "USB chargers";
            icon = "mdi:usb-port";
          }
          # The rack's three against each other: this is the view that
          # answers "is something in the rack drawing more than it was".
          {
            type = "custom:mini-graph-card";
            name = "Rack";
            icon = "mdi:server";
            entities = lib.mapAttrsToList (_: c: {
              entity = c.power;
              name = lib.removeSuffix " Charger" c.name;
            }) rack;
            hours_to_show = 24;
            points_per_hour = 4;
            line_width = 2;
            show = {
              fill = "fade";
              points = false;
            };
            grid_options.columns = "full";
          }
        ]
        ++ lib.mapAttrsToList (_: c: {
          type = "tile";
          entity = c.power;
          icon = "mdi:usb-port";
          inherit (c) name;
        }) chargers;
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          {
            type = "heading";
            heading = "Ports in use";
            icon = "mdi:usb";
          }
          # Every port actually delivering something, biggest first. 0.4 W
          # rather than 0: an idle port with something plugged into it still
          # trickles a fraction of a watt, and listing six of those per
          # charger would bury the ports that matter.
          {
            type = "custom:auto-entities";
            card = {
              type = "entities";
              state_color = true;
            };
            filter = {
              include = [
                {
                  integration = "anker_solix";
                  domain = "sensor";
                  attributes.unit_of_measurement = "W";
                  state = "> 0.4";
                  entity_id = "sensor.*_usb_*_power";
                }
              ];
            };
            sort = {
              method = "state";
              numeric = true;
              reverse = true;
            };
            grid_options.columns = "full";
          }
          {
            type = "heading";
            heading = "Charger use";
            icon = "mdi:chart-bar";
          }
          # The kWh integrated from those watts
          # (../anker_solix/default.nix). A Riemann sum is state_class
          # total_increasing, so a day's use is its change, as with Sense's
          # daily figure above.
          {
            type = "statistics-graph";
            entities = lib.mapAttrsToList (_: c: c.energy) chargers;
            stat_types = [ "change" ];
            period = "day";
            days_to_show = 30;
            chart_type = "bar";
            grid_options.columns = "full";
          }
        ];
      }
    ];
  };
}
