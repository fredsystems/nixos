# The Energy tab of the Home dashboard (./default.nix), from Sense
# (../energy.nix): the house's power now and over the day, what is drawing
# it, and daily use.
#
# Sense keeps learning devices, so "Running now" is not a list: it is every
# Sense power sensor above 5 W, biggest first (auto-entities), with the
# monitor's whole-house figures left out.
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
    ];
  };
}
