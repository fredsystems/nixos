# Plan 13: Some lights off when leaving

- **Status:** stub, written 2026-12-04. Decompose at activation.
- **Depends on:** Plan 06 (the device table and house mode).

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

## Open questions

1. **Which lights.** The agent's starting proposal, to be edited by the
   owner: every indoor light except the Server Room Light; not the
   Front Porch or Back Porch lights.
2. **Notification.** Tell the phone which lights were turned off, or
   stay quiet?
3. **Manual Away.** Should a hand-picked Away also turn them off, or
   only leaving detected by the phone?
4. **Fans.** Is a fan-off set wanted too (Office, Living Room, Master
   Bedroom), as a separate list?

## Outline

1. The set in `devices.nix`, with an assertion that every name exists.
2. One automation in `house-mode.nix` (or `automations.nix`): trigger
   `input_select.house_mode` to Away, action `light.turn_off` on the
   members that are on, `continue_on_error`.
3. Verification: the corehub template-parse check and
   `scripts/impacted-hosts.sh --eval`; then the owner leaves with some
   of the set on, and one light outside it, and checks the result.
