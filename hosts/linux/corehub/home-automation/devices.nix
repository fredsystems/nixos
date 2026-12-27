# The Z-Wave devices, by node. Plan 06, 6.8.
#
# Identified by the owner at the house on 2026-11-26. Each device, the switch
# in the wall or the plug, is named for its load, and its one control entity
# shows under that name (nameFromDevice), with an entity ID made from it;
# automations refer to those entity IDs. Home Assistant 2026.11 names a new
# entity "<device> <entity>", so a name on the entity as well would read
# "Office Fan Office Fan" (owner's choice, 2026-11-27). Entities from before
# keep the names they had.
#
# Nodes are matched by registry identifier "<home id>-<node id>", the home ID
# being d4558e0a in decimal.
#
# An on/off switch or plug whose load is a light (lightSwitch, lampPlug) is
# also wrapped in a template light of the same name, light.<name>, so Apple
# Home and Siri treat it as a light. A template light rather than the `switch`
# light platform: that one copies the switch's registry ID when Home Assistant
# starts, so on a fresh install, before Z-Wave has created the switch, it gets
# no registry entry and cannot be given an area. The wrapper has no device, so
# it is given the switch's area directly, and the switch entity is hidden so
# each load shows once. The switch still works; automations may use either.
#
# Areas are grouped into floors. Areas, floors and loads have icons, so each
# is recognisable at a glance (owner, 2026-11-28): a load's icon is its
# kind's unless `icons` names it.
{ config, lib, ... }:
let
  homeId = "3562376714";

  slug = name: lib.toLower (lib.replaceStrings [ " " ] [ "_" ] name);

  domains = {
    dimmer = "light";
    motionDimmer = "light";
    motionSwitch = "switch";
    switch = "switch";
    lightSwitch = "switch";
    lampPlug = "switch";
    lock = "lock";
    fan = "fan";
  };

  kindIcons = {
    dimmer = "mdi:ceiling-light";
    motionDimmer = "mdi:ceiling-light";
    lightSwitch = "mdi:ceiling-light";
    lampPlug = "mdi:lamp";
    motionSwitch = "mdi:fan";
    fan = "mdi:ceiling-fan";
  };

  icons = {
    "Master Vanity" = "mdi:vanity-light";
    "Stair Light" = "mdi:wall-sconce";
    "Living Room Lamp" = "mdi:floor-lamp";
    "Front Porch Light" = "mdi:coach-lamp";
    "Back Porch Light" = "mdi:outdoor-lamp";
    "Laundry Room Vent Fan" = "mdi:fan";
    "Garbage Disposal" = "mdi:trash-can";
    "Kitchen Sink Light" = "mdi:light-recessed";
    "Kitchen Overhead Lights" = "mdi:lightbulb-group";
    "Dining Room Light" = "mdi:chandelier";
  };

  areaIcons = {
    "Stairs" = "mdi:stairs";
    "Entrance Hallway" = "mdi:coat-rack";
    "Living Room" = "mdi:sofa";
    "Front Porch" = "mdi:coach-lamp";
    "Laundry Room" = "mdi:washing-machine";
    "Back Porch" = "mdi:grill";
    "Kitchen" = "mdi:silverware-fork-knife";
    "Garage" = "mdi:garage";
    "Office" = "mdi:desk";
    "Server Room" = "mdi:server";
    "Upstairs Hallway" = "mdi:door-open";
    "Master Bedroom" = "mdi:bed-king";
    "Master Bathroom" = "mdi:bathtub";
    "Guest Bathroom" = "mdi:shower";
  };

  wrapsAsLight = [
    "lightSwitch"
    "lampPlug"
  ];

  node = id: kind: area: name: rec {
    inherit id name;
    asLight = lib.elem kind wrapsAsLight;
    icon = icons.${name} or kindIcons.${kind} or null;
    lightId = "light.${slug name}";
    device = {
      identifier = [
        "zwave_js"
        "${homeId}-${toString id}"
      ];
      inherit name area;
      entities = [
        rec {
          domain = domains.${kind};
          nameFromDevice = true;
          entityId = "${domain}.${slug name}";
          hidden = if asLight then true else null;
          inherit icon;
        }
      ];
    };
  };

  # Bound rather than inline: the extra entities below are appended to the
  # one the helper makes, and lib.recursiveUpdate would replace that list
  # instead, dropping the lock entity itself.
  laundryRoomDoor = node 109 "lock" "Laundry Room" "Laundry Room Door";

  table = [
    (node 7 "lampPlug" "Master Bedroom" "Master Bedroom Bed Lamp")
    (node 13 "lightSwitch" "Master Bathroom" "Master Vanity")
    (node 16 "motionDimmer" "Master Bathroom" "Master Bathroom")
    (node 17 "motionSwitch" "Master Bathroom" "Master Bathroom Vent")
    (node 19 "dimmer" "Master Bedroom" "Master Bedroom Light")
    (node 23 "dimmer" "Server Room" "Server Room Light")
    (node 24 "fan" "Server Room" "Server Room Fan")
    (node 32 "motionDimmer" "Guest Bathroom" "Guest Bathroom Main Light")
    (node 33 "motionDimmer" "Guest Bathroom" "Guest Bathroom Second Light")
    (node 34 "motionSwitch" "Guest Bathroom" "Guest Bathroom Vent Fan")
    (node 38 "lightSwitch" "Stairs" "Stair Light")
    (node 41 "lightSwitch" "Entrance Hallway" "Entrance Hallway Light")
    (node 42 "dimmer" "Living Room" "Living Room Light")
    (node 43 "fan" "Living Room" "Living Room Fan")
    (node 44 "lampPlug" "Living Room" "Living Room Lamp")
    (node 46 "lightSwitch" "Front Porch" "Front Porch Light")
    (node 48 "lightSwitch" "Laundry Room" "Laundry Room Light")
    (node 49 "switch" "Laundry Room" "Laundry Room Vent Fan")
    (node 50 "lightSwitch" "Back Porch" "Back Porch Light")
    (node 52 "switch" "Kitchen" "Garbage Disposal")
    (node 53 "dimmer" "Kitchen" "Kitchen Sink Light")
    (node 97 "lightSwitch" "Kitchen" "Kitchen Overhead Lights")
    # Enbrighten 800 series dimmer, included with S2 Authenticated on
    # 2026-11-27, replacing node 56, which left the network (6.9).
    (node 103 "dimmer" "Kitchen" "Dining Room Light")
    # GE 800 series on/off switch, included with S2 Authenticated on
    # 2026-11-27, replacing the Office Light switch that left the network.
    (node 104 "lightSwitch" "Office" "Office Light")
    # Jasco 14314 fan speed control, included on 2026-11-27 (no S2), replacing
    # the Office Fan control that left the network.
    (node 105 "fan" "Office" "Office Fan")
    # GE 800 series on/off switch, included with S2 Authenticated on
    # 2026-11-27, replacing the Upstairs Hallway Light switch, node 37 (in
    # the stair light's box, included just before it; silent since minutes
    # before the replacements went in). Node 37 was removed as failed on
    # 2026-11-28.
    (node 106 "lightSwitch" "Upstairs Hallway" "Upstairs Hallway Light")
    # Jasco 14314 fan speed control, included on 2026-11-27 (no S2), replacing
    # the Master Bedroom Fan control that left the network.
    (node 107 "fan" "Master Bedroom" "Master Bedroom Fan")
    # Minoston MP21Z 800 series plug, included with S2 Authenticated on
    # 2026-11-27: the living room's second lamp.
    (node 108 "lampPlug" "Living Room" "Living Room Lamp 2")
    # Kwikset SmartCode 910 deadbolt, re-included with S0 as node 102 on
    # 2026-11-26 (it was node 81, included with the old, lost S0 key). See
    # ./zwave-js.nix for the device-file override its interview needs.
    #
    # Its other entities are disabled. Among them is "Current status of the
    # door", which reads Open whatever the door does: the Door Lock report has
    # a door-position field, the 910 has no door sensor, and it leaves the
    # field at 0, which means open. The lock-mode and local-protection
    # selectors go too. The battery and jam entities feed the alerts in
    # modules/monitoring/master/alert-rules/home-automation-alerts.yaml.
    (lib.recursiveUpdate (node 102 "lock" "Entrance Hallway" "Front Door") {
      device.keepEntities = [
        "lock.front_door"
        "sensor.front_door_lock_battery_level"
        "binary_sensor.front_door_lock_lock_jammed"
        "binary_sensor.front_door_lock_charge_battery_soon"
        "binary_sensor.front_door_lock_charge_battery_now"
        "sensor.node_102_node_status"
        "button.node_102_ping"
      ];
    })
    # The second Kwikset SmartCode 910, on the laundry room's exterior door,
    # excluded and then included with S0 as node 109 on 2026-12-27. Same
    # product IDs as node 102 (0x90 0x1 0x1), so ./zwave-js.nix's device-file
    # override applies to it too and its interview completed in six seconds
    # rather than failing on late secure replies.
    #
    # Unlike node 102, whose extra entities were only kept and so still carry
    # the IDs Home Assistant gave them, this one's are named here: a device
    # rename does not rewrite entity IDs, so declaring them is the only way
    # they do not stay `*_smart_code_with_home_connect_technology_*` forever.
    # The IDs chosen are what ../monitoring.nix's globs already collect
    # (`sensor.*_battery_level`, `binary_sensor.*_lock_jammed`), so the
    # battery, jam and unavailability alerts cover this lock with no rule
    # change.
    #
    # The same entities are dropped as on node 102, for the same reasons: a
    # "Current status of the door" that reads Open whatever the door does,
    # and the lock-mode and local-protection selectors.
    (
      laundryRoomDoor
      // {
        device = laundryRoomDoor.device // {
          entities = laundryRoomDoor.device.entities ++ [
            {
              domain = "sensor";
              originalName = "Battery level";
              entityId = "sensor.laundry_room_door_battery_level";
            }
            {
              domain = "binary_sensor";
              originalName = "Lock jammed";
              entityId = "binary_sensor.laundry_room_door_lock_jammed";
            }
            {
              domain = "binary_sensor";
              originalName = "Charge battery soon";
              entityId = "binary_sensor.laundry_room_door_charge_battery_soon";
            }
            {
              domain = "binary_sensor";
              originalName = "Charge battery now";
              entityId = "binary_sensor.laundry_room_door_charge_battery_now";
            }
          ];
          keepEntities = [
            "lock.laundry_room_door"
            "sensor.laundry_room_door_battery_level"
            "binary_sensor.laundry_room_door_lock_jammed"
            "binary_sensor.laundry_room_door_charge_battery_soon"
            "binary_sensor.laundry_room_door_charge_battery_now"
            "sensor.node_109_node_status"
            "button.node_109_ping"
          ];
        };
      }
    )
  ];

  devices = map (n: n.device) table;

  # Switches that command other devices directly through an association
  # group (Plan 06, 6.21): source load -> group -> target loads, by the names
  # in the table above. Applied by modules/services/zwave-js-associations;
  # group 1 (Lifeline) is never declared. A pair zwave-js forbids (an
  # unsecured switch to an S2 device: Kitchen Overhead Lights -> Dining Room
  # Light, Living Room Light -> Living Room Lamp 2) fails the service, so
  # those wait until both ends share a security class.
  associations = {
    "Kitchen Overhead Lights"."2" = [ "Kitchen Sink Light" ];
    "Master Bedroom Light"."2" = [
      "Master Vanity"
      "Master Bedroom Bed Lamp"
    ];
    "Living Room Light"."2" = [ "Living Room Lamp" ];
  };

  nodeOf =
    name:
    (lib.findFirst (
      n: n.name == name
    ) (throw "devices.nix associations: no device named ${name}") table).id;
  lights = lib.filter (n: n.asLight) table;

  floors = {
    Upstairs = {
      level = 1;
      icon = "mdi:home-floor-2";
      areas = [
        "Office"
        "Server Room"
        "Upstairs Hallway"
        "Master Bedroom"
        "Master Bathroom"
        "Guest Bathroom"
      ];
    };
    Downstairs = {
      level = 0;
      icon = "mdi:home-floor-1";
      areas = lib.subtractLists floors.Upstairs.areas (lib.unique (map (d: d.area) devices));
    };
  };

  wrapper =
    n:
    let
      switch = (lib.head n.device.entities).entityId;
    in
    {
      inherit (n.device) name;
      unique_id = "light_wrapper_${slug n.device.name}";
      state = "{{ is_state('${switch}', 'on') }}";
      availability = "{{ has_value('${switch}') }}";
      turn_on = [
        {
          action = "switch.turn_on";
          target.entity_id = switch;
        }
      ];
      turn_off = [
        {
          action = "switch.turn_off";
          target.entity_id = switch;
        }
      ];
    };
in
{
  services = {
    zwave-js-associations = {
      enable = true;
      nodes = lib.mapAttrs' (
        source: groups: lib.nameValuePair (toString (nodeOf source)) (lib.mapAttrs (_: map nodeOf) groups)
      ) associations;
    };

    home-assistant-reconciler = {
      inherit devices floors areaIcons;
      # Every area on a floor, including ones other files add (cameras.nix).
      areas = lib.unique (
        lib.concatMap (f: f.areas) (lib.attrValues config.services.home-assistant-reconciler.floors)
      );
      pruneFloors = true;
      entities = map (n: {
        entityId = n.lightId;
        inherit (n.device) area;
        inherit (n) icon;
      }) lights;
    };

    home-assistant.config.template = [ { light = map wrapper lights; } ];
  };
}
