# The Climate tab of the Home dashboard (./default.nix), from the ecobee
# (../climate.nix): the thermostat, each room's temperature and occupancy
# now and over the day, when the heating ran, and the weather outside.
#
# Rooms come from `temperatures`, the same area -> sensor map the Home tab's
# room tiles use; each ecobee sensor's occupancy is its temperature sensor's
# twin, binary_sensor.<room>_occupancy.
{
  lib,
  temperatures,
}:
let
  thermostat = "climate.main_floor";

  occupancy =
    sensor:
    "binary_sensor.${lib.removeSuffix "_temperature" (lib.removePrefix "sensor." sensor)}_occupancy";

  rooms = lib.attrsToList temperatures;
in
{
  view = {
    title = "Climate";
    path = "climate";
    icon = "mdi:thermostat";
    type = "sections";
    max_columns = 4;
    sections = [
      {
        type = "grid";
        cards = [
          {
            type = "heading";
            heading = "Thermostat";
            icon = "mdi:thermostat";
          }
          {
            type = "thermostat";
            entity = thermostat;
            features = [
              {
                type = "climate-hvac-modes";
                hvac_modes = [
                  "heat"
                  "cool"
                  "heat_cool"
                  "off"
                ];
              }
            ];
            grid_options.columns = "full";
          }
          {
            type = "tile";
            entity = "sensor.main_floor_humidity";
            name = "Humidity";
          }
        ];
      }
      {
        type = "grid";
        cards = [
          {
            type = "heading";
            heading = "Rooms";
            icon = "mdi:home-thermometer";
          }
        ]
        ++ map (r: {
          type = "custom:mushroom-template-card";
          entity = r.value;
          primary = r.name;
          icon = "mdi:thermometer";
          color = "{{ 'green' if is_state('${occupancy r.value}', 'on') else 'disabled' }}";
          secondary = "{{ states(entity, with_unit=True) }}{{ ' · occupied' if is_state('${occupancy r.value}', 'on') else '' }}";
          tap_action.action = "more-info";
        }) rooms;
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          {
            type = "heading";
            heading = "Outside";
            icon = "mdi:weather-partly-cloudy";
          }
          {
            type = "weather-forecast";
            entity = "weather.main_floor";
            forecast_type = "daily";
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
            heading = "Today";
            icon = "mdi:chart-line";
          }
          {
            type = "custom:mini-graph-card";
            name = "Room temperatures";
            icon = "mdi:home-thermometer";
            entities = map (r: {
              entity = r.value;
              inherit (r) name;
            }) rooms;
            hours_to_show = 24;
            points_per_hour = 4;
            line_width = 2;
            show = {
              points = false;
              legend = true;
            };
            grid_options.columns = "full";
          }
          # The thermostat's history shows when it was heating or cooling.
          {
            type = "history-graph";
            title = "Heating and cooling";
            hours_to_show = 24;
            entities = [ thermostat ];
            grid_options.columns = "full";
          }
        ];
      }
    ];
  };
}
