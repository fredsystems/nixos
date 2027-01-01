# The account's five Anker 250W Prime Chargers (A2345), keyed by the serial
# the integration builds its device identifier from, and everything derived
# from each one's name. Imported by ./default.nix, ../energy.nix and
# ../dashboard/energy.nix, so the table is stated once.
#
# `app` is the name the charger carries in the Anker app, which is not
# cosmetic: Home Assistant generated the entity IDs of the twelve diagnostic
# entities the integration created on its first load from that name, and
# those IDs never moved when the devices were renamed here.
#
# `name` and `area` are what this repo calls it. Everything the integration
# created afterwards -- every port reading and port switch -- is named from
# the two together, which is where `prefix` comes from.
lib:
let
  slug = s: lib.toLower (lib.replaceStrings [ " " ] [ "_" ] s);

  charger =
    serial: attrs:
    let
      # As Home Assistant builds it: the area, then the device name. This is
      # derived rather than written out five times so that the table stays
      # the only place a charger is described; it was checked against the
      # entity registry of all five.
      prefix = "${slug attrs.area}_${slug attrs.name}";
    in
    attrs
    // {
      inherit serial prefix;

      # What the charger is delivering across all six ports, in watts.
      power = "sensor.${prefix}_dc_output_power_total";

      # Its kWh, integrated from `power` by ./default.nix.
      energy = "sensor.${slug attrs.name}_energy";

      # How often it is asked to publish its status. 0 means never, which is
      # where it starts; see the automation in ./default.nix.
      interval = "number.${slug attrs.app}_mqtt_status_interval";

      # Its six port switches, by the unique ID the integration gives them.
      portSwitches = "${lib.toLower serial}_usb(c_[1-4]|a)_switch";
    };
in
lib.mapAttrs charger {
  AQLQJB1G22201940 = {
    app = "Infra";
    name = "Infra Charger";
    area = "Server Room";
    role = "infrastructure";
  };
  AQLQJB1F52602537 = {
    app = "HFDL";
    name = "HFDL Charger";
    area = "Server Room";
    role = "infrastructure";
  };
  AQLQJB1F52602569 = {
    app = "Radios";
    name = "Radios Charger";
    area = "Server Room";
    role = "infrastructure";
  };
  AQLQJB1F52602031 = {
    app = "Living Room";
    name = "Living Room Charger";
    area = "Living Room";
    role = "household";
  };
  AQLQJB1F52602572 = {
    app = "Bedroom";
    name = "Bedroom Charger";
    area = "Master Bedroom";
    role = "household";
  };
}
