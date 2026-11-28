# The Brother HL-L2340D laser printer (owner, 2026-11-28), through the
# official brother integration: toner and drum life, page count and status,
# read over SNMP with the default "public" community. Checked with the
# brother library from the LAN. Home Assistant also follows the printer's
# zeroconf advertisement, keyed by its serial, so a new DHCP address is
# picked up without changing this file.
{
  services.home-assistant.extraComponents = [ "brother" ];

  services.home-assistant-reconciler.integrations.brother.steps.user = {
    host = "192.168.31.174";
    type = "laser";
    advanced_settings = {
      port = 161;
      community = "public";
    };
  };
}
