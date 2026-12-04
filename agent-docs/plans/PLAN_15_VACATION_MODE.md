# Plan 15: Vacation mode

- **Status:** stub, recorded 2026-12-04 so the idea is not lost. Not
  wanted yet; no design work until the owner activates it.
- **Depends on:** Plan 06 (house mode) and Plan 13 (lights off on
  leaving).

## Goal

A house mode for long absences, distinct from an afternoon Away.

## Ideas to weigh at activation

Not decisions. A list to start from:

- A fourth `input_select.house_mode` value, or a separate toggle on top
  of Away. House mode's rules (arm on weak signals, disarm only on
  deliberate ones) apply unchanged.
- Presence simulation: a few lights on and off in the evening, with
  jitter, as the front porch already does.
- The 18-hour Home expiry, the Good Night checks and the person-indoors
  notification during a vacation.
- Thermostat (ecobee) setback, Rachio, the robot vacuum's schedule.
- Exiting it: arriving home, or only deliberately.
