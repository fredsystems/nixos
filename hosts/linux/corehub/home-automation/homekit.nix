# Home Assistant's HomeKit Bridge, for the Home app, Siri, Control Center
# and the Watch. agent-docs/plans/PLAN_08_HOMEKIT.md.
#
# Declared in configuration.yaml, which Home Assistant imports into its
# config entry on every start, so the reconciler keeps it. Pairing with the
# Home app is the one manual step: Home Assistant shows the code as a
# notification until the bridge is paired.
#
# An explicit allowlist, built from ./devices.nix, ./automations.nix and
# nvrhub's cameras, so a device added to Home
# Assistant is never silently added to Apple Home.
{
  config,
  inputs,
  lib,
  ...
}:
let
  # "Hey Siri, turn everything on" must not start it.
  notExposed = [ "switch.garbage_disposal" ];

  # Switches that ./devices.nix also wraps as lights are exposed as the light,
  # so Siri's "lights" commands and the Home app's light controls include
  # them.
  # The wrapper is light.<same name>; it switches the switch it wraps.
  wrapped = lib.concatMap (
    t: map (l: (lib.head l.turn_on).target.entity_id) (t.light or [ ])
  ) config.services.home-assistant.config.template;
  expose = id: if lib.elem id wrapped then "light.${lib.removePrefix "switch." id}" else id;

  # ./automations.nix's scripts, as switches: "Hey Siri, turn on Good Night".
  scripts = map (name: "script.${name}") (lib.attrNames config.services.home-assistant.config.script);

  # Frigate's cameras on nvrhub; the Frigate integration names each one
  # camera.<Frigate name>. Plan 08, 8.6. Live video is nvrhub's go2rtc
  # restream, re-encoded here to H.264 at what the viewing device asks for,
  # only while someone watches.
  frigateCameras = lib.attrNames inputs.self.nixosConfigurations.nvrhub.config.services.frigate.settings.cameras;

  # Each camera is its own accessory (see `accessories`), with a fixed
  # HomeKit name and port. "... Camera" so the front door's does not share a
  # name with the lock.
  cameraAccessories = {
    # A doorbell in the Home app, not only a camera: the Reolink doorbell's
    # press (./reolink.nix) rings it, with a snapshot, on the phones and
    # HomePods. Apple Home's only doorbell notification (owner, 2026-11-28).
    doorbell = {
      name = "Doorbell";
      port = 21065;
      linkedDoorbellSensor = "binary_sensor.doorbell_visitor";
    };
    front_door = {
      name = "Front Door Camera";
      port = 21066;
    };
    inside_garage = {
      name = "Garage Camera";
      port = 21067;
    };
    kitchen = {
      name = "Kitchen Camera";
      port = 21068;
    };
    living_room = {
      name = "Living Room Camera";
      port = 21069;
    };
    # Port kept from when it was the "office" camera, so the pairing follows.
    server_room = {
      name = "Server Room Camera";
      port = 21070;
    };
    upstairs_hall = {
      name = "Upstairs Hall Camera";
      port = 21071;
    };
  };

  # Entities that Home Assistant's HomeKit docs say must be their own
  # accessory, not bridged: cameras, locks, TVs and activity remotes. Each is
  # a separate HomeKit instance and a separate one-time pairing in the Home
  # app. Ports are fixed per entity, because Home Assistant matches a YAML
  # entry to its config entry, and so to its pairing, by name or port.
  accessories = {
    "lock.front_door" = {
      name = "Front Door";
      port = 21064;
    };
    # The laundry room's deadbolt (./devices.nix, node 109). Its own
    # accessory and its own pairing, as every lock must be; the next free
    # port after the floodlight's.
    "lock.laundry_room_door" = {
      name = "Laundry Room Door";
      port = 21074;
    };
    # MyQ's opener (./myq), at the owner's choice (2026-11-27). HomeKit
    # treats a garage door as secure: opening it needs an unlocked device.
    "cover.garage_door" = {
      name = "Garage Door";
      port = 21072;
    };
    # The front door camera's floodlight (./reolink.nix), at the owner's
    # choice (2026-11-28).
    "light.front_door_floodlight" = {
      name = "Front Door Floodlight";
      port = 21073;
    };
  }
  // lib.mapAttrs' (cam: a: lib.nameValuePair "camera.${cam}" a) cameraAccessories;

  # The Z-Wave devices' named entities only. Other integrations' devices
  # (Alarm.com's panel and sensors, Sense) are named and placed by the
  # reconciler too, but stay out of Apple Home unless listed here on purpose:
  # the alarm panel in particular must not become something Siri can disarm.
  zwaveDevices = lib.filter (
    d: lib.head d.identifier == "zwave_js"
  ) config.services.home-assistant-reconciler.devices;

  # Each device's one control entity, which is the entity the reconciler
  # names after the device (nameFromDevice). A device may declare more --
  # the laundry room door lock names its battery and jam entities so they
  # get sensible IDs (./devices.nix) -- and those are diagnostics, not
  # something to control from the Home app. Filtering on nameFromDevice
  # rather than listing them keeps that true for the next such device, and
  # matches node 102, whose equivalents were never declared at all.
  bridged =
    scripts
    ++ map expose (
      lib.subtractLists notExposed (
        lib.concatMap (d: map (e: e.entityId) (lib.filter (e: e.nameFromDevice) d.entities)) zwaveDevices
      )
    );

  exposed = lib.subtractLists (lib.attrNames accessories) bridged;

  lanAddress = "192.168.31.20";
  port = 21063;

  # Bound to and advertised on the LAN address only. Left alone, each would
  # also advertise the tailscale and docker addresses, and a phone or the
  # HomePod could pick one it cannot reach.
  network = {
    ip_address = lanAddress;
    advertise_ip = lanAddress;
  };
in
{
  services.home-assistant = {
    extraComponents = [ "homekit" ];

    config.homekit = [
      (
        network
        // {
          name = "Home Assistant Bridge";
          inherit port;
          filter.include_entities = exposed;
        }
      )
    ]
    ++ lib.mapAttrsToList (
      entity: a:
      network
      // {
        inherit (a) name port;
        mode = "accessory";
        filter.include_entities = [ entity ];
      }
      // lib.optionalAttrs (a ? linkedDoorbellSensor) {
        entity_config.${entity}.linked_doorbell_sensor = a.linkedDoorbellSensor;
      }
    ) accessories;
  };

  # HomeKit reads entity IDs only when it starts, and a device added in the
  # same deploy is renamed by the reconciler after that, so it would be
  # missing until the next restart (the new fans, 2026-11-27).
  services.home-assistant-reconciler.afterRename = [ "homekit.reload" ];

  # The bridge's and accessories' HAP ports. mDNS (UDP 5353) is already open
  # for avahi.
  networking.firewall.allowedTCPPorts = [ port ] ++ lib.mapAttrsToList (_: a: a.port) accessories;

  assertions = [
    {
      assertion = lib.attrNames cameraAccessories == frigateCameras;
      message = ''
        corehub: homekit.nix gives HomeKit accessories to
        ${toString (lib.attrNames cameraAccessories)}, but nvrhub's Frigate has
        ${toString frigateCameras}. Give each camera a name and port here.
      '';
    }
  ];
}
