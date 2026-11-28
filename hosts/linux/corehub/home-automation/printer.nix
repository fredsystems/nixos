# The Brother HL-L2340D laser printer (owner, 2026-11-28), through the
# official brother integration: toner and drum life, page count and status,
# read over SNMP with the default "public" community. Checked with the
# brother library from the LAN. Home Assistant also follows the printer's
# zeroconf advertisement, keyed by its serial, so a new DHCP address is
# picked up without changing this file.
#
# In the office (owner, 2026-11-28), as "Printer", keeping its status, toner,
# drum and page count and the alerts worth having; the rest is disabled.
let
  serial = "u63879a5n701170";

  kept = [
    {
      domain = "sensor";
      key = "printer_status";
      id = "status";
    }
    {
      domain = "sensor";
      key = "black_toner_remaining";
      id = "toner";
    }
    {
      domain = "sensor";
      key = "drum_remaining_life";
      id = "drum_life";
    }
    {
      domain = "sensor";
      key = "drum_remaining_pages";
      id = "drum_pages_left";
    }
    {
      domain = "sensor";
      key = "page_counter";
      id = "total_pages";
    }
    {
      domain = "binary_sensor";
      key = "jammed";
      id = "paper_jam";
    }
    {
      domain = "binary_sensor";
      key = "no_paper";
      id = "no_paper";
    }
    {
      domain = "binary_sensor";
      key = "low_toner";
      id = "low_toner";
    }
    {
      domain = "binary_sensor";
      key = "no_toner";
      id = "no_toner";
    }
    {
      domain = "binary_sensor";
      key = "door_open";
      id = "door_open";
    }
  ];

  entities = map (k: {
    inherit (k) domain;
    uniqueId = "${serial}_${k.key}";
    entityId = "${k.domain}.printer_${k.id}";
  }) kept;
in
{
  services.home-assistant.extraComponents = [ "brother" ];

  services.home-assistant-reconciler = {
    integrations.brother.steps.user = {
      host = "192.168.31.174";
      type = "laser";
      advanced_settings = {
        port = 161;
        community = "public";
      };
    };

    devices = [
      {
        identifier = [
          "brother"
          "U63879A5N701170"
        ];
        name = "Printer";
        area = "Office";
        inherit entities;
        keepEntities = map (e: e.entityId) entities;
      }
    ];
  };
}
