# Plan 13: Some lights off when leaving

- **Status:** complete (merged 2026-12-05, #3138), ahead of Plan 11 by
  the owner's decision; see "Execution model".
- **Depends on:** Plan 06 (the device table and house mode).
- **Branch:** `feat/lights-off-on-leaving`, one PR for 13.1-13.4.

## Goal

When the owner leaves the house, a chosen set of lights that are on
turns off. Lights not in the set are left as they are.

## Background

What exists on corehub (`hosts/linux/corehub/home-automation/`):

- **"Left" is already defined once.** `house-mode.nix` moves
  `input_select.house_mode` to Away once `zone.home` has been empty and
  `person.fred` known away for 5 minutes, re-checked every 5 minutes
  and at start. Away can also be chosen by hand on the dashboard. Away
  already arms the alarm STAY (`house_mode_away_arms`).
- **Every light is a `light.*` entity.** Dimmers are `light.<slug>`
  directly; on/off switches and plugs whose load is a light
  (`lightSwitch`, `lampPlug`) are wrapped as template lights of the
  same name in `devices.nix`. So one `light.turn_off` covers both.
- **Good Night** already turns off every light outside Front Porch
  (`automations.nix`, by area). Nothing does anything to lights on
  leaving.
- The front porch is on a sunset/sunrise schedule.

## Decisions

Proposed, confirmed at activation:

- **Triggered by the mode becoming Away**, not by `person.fred` or the
  zone. That keeps one definition of "left" (with its 5-minute
  debounce and its unknown/unavailable handling), and a hand-picked
  Away turns them off too.
- **The set is declared in `devices.nix`**, as a per-load flag or a
  list by load name, so it lives beside the loads it names and a
  renamed load fails the build (the same `nodeOf`-style lookup the
  associations table uses). The automation reads it and targets entity
  IDs, never areas, since "some but not all" cuts across areas.
- **Only on the transition.** A light turned on from the Home app or
  Siri while away stays on. Nothing turns back on when he arrives.
- **Fans are not lights** and are not in scope; `light.turn_off` cannot
  touch them.

## Decisions at activation

By the owner, 2026-12-04. These widen the goal and replace the open
questions and the outline above.

- **The set**, turned off on Away if on:
  - Lights: Master Bedroom Light, Master Bedroom Bed Lamp, Master
    Vanity, Master Bathroom, Guest Bathroom Main Light, Guest Bathroom
    Second Light, Upstairs Hallway Light, Office Light, Stair Light,
    Entrance Hallway Light, Living Room Lamp, Living Room Lamp 2,
    Kitchen Overhead Lights, Kitchen Sink Light, Laundry Room Light and
    Back Porch Light.
  - Fans (question 4: yes, as a separate list): Office Fan, Living
    Room Fan and Master Bedroom Fan. The Server Room Fan and the vent
    fans are not included.
  - Left alone: Server Room Light, Front Porch Light (on its own sunset
    schedule) and the Front Door Floodlight.
- **The evening pair**, Dining Room Light and Living Room Light, so the
  house looks lived in:
  - Left on when leaving, if they are on.
  - While Away, turned on about 30 minutes before sunset.
  - While Away, turned off after midnight if on. Leaving between
    midnight and sunrise turns them off with the set.
  - Both times are jittered by 0-15 minutes, as the front porch is.
    The jitter at midnight is the automation's, not the owner's.
- **Notification** (question 2): only if anything was on, listing what
  was turned off.
- **Any Away** (question 3): a hand-picked Away counts too, as
  proposed.
- **Fans are in scope**, superseding "Fans are not lights" above. The
  action is `homeassistant.turn_off`, so one call covers both domains.
- **Declared in a module of its own**,
  `hosts/linux/corehub/home-automation/away.nix`, not in `devices.nix`
  as proposed. It now holds three automations as well as the lists,
  which makes it its own concept, and `devices.nix` has no way to hand
  the lists to another module. A load is named as in `devices.nix`,
  and an assertion fails the build unless every name resolves to an
  entity ID the reconciler declares, so a renamed load still fails the
  build.

## Execution model

In order, on `feat/lights-off-on-leaving`, one PR. 13.1-13.3 are one
commit, because the three automations share the lists. 13.4 deploys
corehub, which needs the owner's go-ahead, and then waits for him to
leave.

**Completes ahead of Plan 11, as a documented exception** to
`plan-sequencing-discipline`'s contiguous-prefix rule, as Plan 12 did.
The owner decided (2026-12-04) that this plan goes ahead regardless of
Plan 11. Neither depends on the other.

## Subtasks

### 13.1 -- The lists

Scope: `hosts/linux/corehub/home-automation/away.nix` (new) and
`hosts/linux/corehub/home-automation/default.nix`.

What: `offOnLeaving` (lights and fans) and `evening`, by load name.
Two assertions: every name resolves to a declared entity, and no light
is in both lists.

Verification: corehub evaluates. A misspelt load (`"Ofice Fan"`)
fails it with `fan.ofice_fan not declared in devices.nix`.

Done.

### 13.2 -- Off on leaving

Scope: `away.nix`.

What: `away_loads_off`. Triggered by `input_select.house_mode` becoming
Away. Targets the set, plus the evening pair before sunrise, and turns
off those that are on with `continue_on_error`. If any were on, it
waits up to a minute for them to report off, then notifies
`mobile_app_iphone` with what turned off and what is still on. It
judges by the loads' states, so a failed command is never reported as
done (PR review). Widening `targets`
inside the `if` relies on the variables action updating an outer
variable (Home Assistant 2025.4 and later).

Verification: `.#checks.x86_64-linux.home-assistant-templates` and
`scripts/impacted-hosts.sh --os linux --eval` (corehub only).

Done.

### 13.3 -- The evening pair while away

Scope: `away.nix`.

What: `away_evening_lights_on` runs at sunset minus 30 minutes and
`away_evening_lights_off` at midnight and at Home Assistant start, the
start trigger so a restart over midnight does not leave them on all
night. It also runs when either light reports on after being unknown or
unavailable: Z-Wave may not have reported them yet at start. The off
automation only runs between midnight and sunrise with either light on.
Both wait out the jitter and check that the mode is still Away before
acting. The off automation also checks again that it is before sunrise,
because the delay can run past it (PR review).

Verification: as 13.2.

Done.

### 13.4 -- Deploy and leave

Scope: none in the repository; this is corehub at runtime.

What: with the owner's go-ahead, deploy corehub. Then:

- Leave with some of the set on, a fan on, one of the evening pair on
  and the Server Room Light on. Expected: the set and the fan go off,
  the notification lists them, and the evening light and the Server
  Room Light stay on.
- While away over a sunset, the evening pair comes on, and after
  midnight it goes off. Both show in the automations' traces.
- Sooner, while Away: "Run actions" on either automation's page skips
  its conditions (not the Away check after the jitter), so it tests the
  action only, within 15 minutes. The midnight-to-sunrise window is
  only tested by a real night.

Verification: the list above.
