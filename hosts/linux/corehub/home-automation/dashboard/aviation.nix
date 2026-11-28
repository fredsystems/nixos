# The Aviation tab of the Home dashboard (./default.nix): the house's own
# receivers, not a flight-tracking service. adsbhub's tar1090 map and ACARS
# Hub, both embedded through corehub's nginx (https, so the https dashboard
# may frame them), and the nearest aircraft from sensor.aircraft_overhead
# (../aviation.nix). ACARS Hub has no API for its messages (the UI gets them
# over socket.io), so it is embedded whole rather than read into an entity
# (owner, 2026-11-28).
let
  sensor = "sensor.aircraft_overhead";

  # The nearest aircraft as a table: callsign (or registration), type,
  # altitude, and distance with the compass point they bear from the house.
  nearest = ''
    {%- set planes = state_attr('${sensor}', 'nearby') or [] -%}
    {%- set points = ['N', 'NE', 'E', 'SE', 'S', 'SW', 'W', 'NW'] -%}
    {%- if planes | length == 0 -%}
    Nothing within 50 nm right now.
    {%- else -%}
    | Flight | Aircraft | Altitude | Distance |
    |:--|:--|--:|--:|
    {% for a in planes -%}
    | {{ a.flight or a.reg }} | {{ a.desc or a.type }} | {{ 'ground' if a.alt == 'ground' else ('{:,}'.format(a.alt | int) ~ ' ft') }} | {{ a.dist }} nm {{ points[((a.dir + 22.5) // 45) | int % 8] }} |
    {% endfor -%}
    {%- endif -%}
  '';
in
{
  view = {
    title = "Aviation";
    path = "aviation";
    icon = "mdi:airplane";
    type = "sections";
    max_columns = 4;
    sections = [
      {
        type = "grid";
        column_span = 4;
        cards = [
          {
            type = "heading";
            heading = "Map";
            icon = "mdi:radar";
          }
          {
            type = "iframe";
            url = "https://tar1090.int.fredsystems.org/";
            # A sections view sizes cards by grid rows (56 px each, 8 px
            # apart) and ignores aspect_ratio, so an embed left to the
            # default was a strip (owner). About 900 px.
            grid_options = {
              columns = "full";
              rows = 14;
            };
          }
        ];
      }
      {
        type = "grid";
        column_span = 4;
        cards = [
          {
            type = "heading";
            heading = "ACARS";
            icon = "mdi:message-text";
          }
          {
            type = "iframe";
            url = "https://sdrhub.int.fredsystems.org/acarshub/";
            # About 760 px.
            grid_options = {
              columns = "full";
              rows = 12;
            };
          }
        ];
      }
      {
        type = "grid";
        column_span = 2;
        cards = [
          {
            type = "heading";
            heading = "Overhead now";
            icon = "mdi:airplane-marker";
          }
          {
            type = "markdown";
            content = nearest;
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
            heading = "Tracked";
            icon = "mdi:chart-line";
          }
          {
            type = "custom:mini-graph-card";
            name = "Aircraft with a position";
            icon = "mdi:airplane";
            entities = [ { entity = sensor; } ];
            hours_to_show = 24;
            points_per_hour = 4;
            line_width = 2;
            show = {
              fill = "fade";
              points = false;
            };
            grid_options.columns = "full";
          }
        ];
      }
    ];
  };
}
