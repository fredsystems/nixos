# Monitor data for maranello, keyed by "Make Model Serial" description.
# This format is matched directly by niri (since 0.1.9) and with desc: prefix by Hyprland.
#
# Physical layout (verified by blinking each output via `hyprctl dispatch dpms off <name>`):
#
#   ┌────────────────────────┬────────────────────────┐
#   │ top-left               │ top-right              │
#   │ HDMI-A-1 / SALMQS105747│ DP-1     / SALMQS105749│
#   │ (-2560, -1440)         │ (0, -1440)             │
#   ├────────────────────────┼────────────────────────┤
#   │ bottom-left            │ bottom-right           │
#   │ DP-2     / W8LMQV026228│ DP-3     / SCLMQS041662│
#   │ (-2560, 0)             │ (0, 0)                 │
#   └────────────────────────┴────────────────────────┘
#
# Connector names (DP-n) follow whichever GPU port a cable is in and have
# swapped before; outputs are matched by serial, so only the serials matter.
#
# Note: Hyprland's runtime auto-arrangement of overlapping/missing-coord
# monitors does NOT reflect physical reality on this host -- the coords
# below are the source of truth and were validated by user observation.
#
# bitdepth = 10 is Hyprland-only (niri ignores it). Without it, Hyprland's
# auto-HDR switches to wide colour gamut on an 8-bit output and warns. All
# four links, HDMI-A-1 included, accept XRGB2101010 at 144 Hz.
{
  # Top-left (HDMI-A-1)
  "ASUSTek COMPUTER INC VG27A SALMQS105747" = {
    width = 2560;
    height = 1440;
    refresh = 144.0;
    scale = 1.0;
    bitdepth = 10;
    x = -2560;
    y = -1440;
  };

  # Top-right (DP-1)
  "ASUSTek COMPUTER INC VG27A SALMQS105749" = {
    width = 2560;
    height = 1440;
    refresh = 144.0;
    scale = 1.0;
    bitdepth = 10;
    x = 0;
    y = -1440;
  };

  # Bottom-left (DP-2). Replaced 2026-12; the old panel was SALMQS105752.
  "ASUSTek COMPUTER INC VG27A W8LMQV026228" = {
    width = 2560;
    height = 1440;
    refresh = 144.0;
    scale = 1.0;
    bitdepth = 10;
    x = -2560;
    y = 0;
  };

  # Bottom-right (DP-3)
  "ASUSTek COMPUTER INC VG27A SCLMQS041662" = {
    width = 2560;
    height = 1440;
    refresh = 144.0;
    scale = 1.0;
    bitdepth = 10;
    x = 0;
    y = 0;
  };
}
