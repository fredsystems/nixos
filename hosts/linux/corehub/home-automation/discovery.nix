# What Home Assistant finds on the network and should leave alone. Without
# an integration installed, each discovery of its devices logs an error; with
# it, Home Assistant offers to set the device up instead. (owner, 2026-11-28)
{
  services.home-assistant.extraComponents = [
    # Home Assistant's own HomeKit accessories (./homekit.nix) advertise on
    # the LAN. With this, they are recognised as already paired and dropped
    # quietly; nothing is paired. Without it, about 20 errors an hour.
    "homekit_controller"
    # The Brother printer's IPP advertisement; the printer is set up through
    # the brother integration instead (./printer.nix).
    "ipp"
    # The Withings scale, seen when it renews its DHCP lease. Withings is
    # cloud-only behind OAuth, and the scale is not wanted here.
    "withings"
  ];

  services.home-assistant-reconciler.ignoreDiscoveries = [
    "ipp"
    "withings"
  ];
}
