# Plan 12: Home Assistant in Celsius, otherwise US customary

- **Status:** in progress (activated 2026-12-04), ahead of Plan 11 by
  the owner's decision; see "Execution model".
- **Depends on:** Plan 06 (Home Assistant on corehub).
- **Branch:** `feat/ha-celsius`, one PR for 12.1-12.4.

## Goal

Home Assistant shows and takes temperatures in Celsius everywhere:
the thermostat, its setpoints, weather and temperature sensors. Every
other unit stays US customary (miles, mph, psi, gallons, inches).

## Background

### The precedent

Noctalia had the same gap: one `[weather] unit = metric|imperial` knob
for temperature, wind and elevation together. Branch
`fix/noctalia-celsius-imperial` (`ad573aef`) patches noctalia's source
(`overlays/noctalia-temperature-unit.patch`) to add an independent
`temperature_unit = auto|celsius|fahrenheit`, applies it through
`overlays/default.nix`, and registers it in
`.github/tracked-upstream-fixes.json` against noctalia issue #4722.

### Home Assistant today

`hosts/linux/corehub/home-automation/home-assistant.nix` sets
`homeassistant.unit_system = "us_customary"`. Home Assistant has two
fixed systems, `metric` and `us_customary`. The old top-level
`temperature_unit` key is gone, and there is no third system and no
config key to mix them.

In Home Assistant 2026.11.3 (corehub's), `homeassistant/util/unit_system.py`
defines `US_CUSTOMARY_SYSTEM` as a frozen `UnitSystem` with
`temperature=UnitOfTemperature.FAHRENHEIT`. Temperature conversion does
not go through the system's `conversions` table: every caller reads
`hass.config.units.temperature_unit` directly (climate, weather, sensor,
water_heater, number, HomeKit, MQTT, and others).

Per-entity overrides exist for some domains, stored in the entity
registry's `options`:

| Domain    | Override                                      | corehub entities                  |
| --------- | --------------------------------------------- | --------------------------------- |
| `sensor`  | `options.sensor.unit_of_measurement`          | the three ecobee room sensors     |
| `weather` | `options.weather.temperature_unit`            | `weather.main_floor` (ecobee)     |
| `climate` | none                                          | `climate.main_floor` (ecobee)     |

The reconciler (`modules/services/home-assistant-reconciler`) sets
entity ID, name, area, icon and hidden through
`config/entity_registry/update`, but not `options`.

`a0f73767` added `services.home-assistant.patches` and
`pythonOverrides` (`home-automation/unstable.nix`), so a module can
patch Home Assistant without owning `package`.

HomeKit is unaffected either way: the HAP protocol is Celsius on the
wire, and iOS displays temperatures by the phone's own region settings.

## Options

- **A. Per-entity overrides through the reconciler.** Stock Home
  Assistant; extend the reconciler to set registry `options`. Covers
  the weather entity and the sensors, **not the thermostat**: its
  current temperature and setpoints stay in Fahrenheit. Misses the
  entity that matters most.
- **B. Patch `US_CUSTOMARY_SYSTEM`'s temperature to Celsius.** One
  field in `unit_system.py`, through `services.home-assistant.patches`.
  Everything that reads the system's temperature unit follows,
  thermostat included, and nothing else moves. The same object stays in
  place, so code that compares `hass.config.units` against
  `US_CUSTOMARY_SYSTEM` still sees US customary.
- **C. Metric, with per-entity overrides back to imperial.** The
  reverse of A. Climate would be Celsius, but every distance, speed,
  pressure and volume entity would need an override, and new ones would
  arrive metric. Rejected.

## Recommendation

**B.** It is the only option that reaches the thermostat, it is smaller
than the noctalia patch, and it reuses the patch hook that already
exists.

Risks to check at activation:

- **Integrations that guess "imperial" from the temperature unit**
  rather than from the unit system. Grep Home Assistant's source for
  `temperature_unit == UnitOfTemperature.FAHRENHEIT` and similar in the
  integrations corehub loads (ecobee, Sense, Rachio, Ecovacs, MyQ,
  Alarm.com, Tuya, Reolink, the aviation and fleet sensors).
- **Long-term statistics.** The room sensors' statistics are stored in
  °F. Units in the same class are converted when compiled, but Home
  Assistant may raise a "unit changed" repair; check Developer Tools,
  Statistics once after the switch.
- **Automations and dashboards with literal temperatures.** Any
  numeric threshold or thermostat setpoint written in °F in the Nix
  config must be converted in the same change. Grep
  `hosts/linux/corehub/home-automation/` for them.
- **The patch must apply on every Home Assistant bump.** A failing
  patch fails corehub's build in CI, which is the alarm needed.

## Decisions at activation

By the owner, 2026-12-04:

- **Option B**, as recommended.
- **Tracking:** a permanent local patch with a comment, not an entry in
  `tracked-upstream-fixes.json`. Upstream's two fixed systems are
  deliberate, so there is no fix to wait for, and an entry that can
  never resolve is noise.
- **The check:** a small `runCommand` flake check,
  `home-assistant-unit-system`, that imports `unit_system` from
  corehub's patched package. It is not a VM test. A patch that no
  longer applies already fails corehub's build; the check catches one
  that applies but no longer does what it should.
- **Room tiles:** the Home tab's room tiles round to one decimal rather
  than a whole degree, since one degree Celsius is 1.8 °F.
- **The ecobee's own display:** the owner changes it by hand, in the
  ecobee app or on the thermostat. It is outside this repository.
- **Noctalia:** unrelated. The two can merge in either order.

## Findings at activation

Against Home Assistant 2026.11.3, corehub's:

- **Integrations that guess "imperial" from the temperature unit:**
  none. Temperature is not in the unit system's `conversions` table,
  so the patch moves nothing but temperatures. In the integrations
  corehub loads, including `default_config` and the custom components
  (myq, alarmdotcom, frigate), every reader of
  `hass.config.units.temperature_unit` uses it only for temperatures.
  Those are ecobee's vacation setpoints, tuya, mqtt, homekit and
  prometheus. Prometheus converts °F to °C itself, so its metric names
  (`*_celsius`) and Grafana are unchanged.
- **Literal temperatures in the Nix config:** none. There are no
  thresholds or setpoints in `hosts/linux/corehub/home-automation/`.
  The one display effect is the room tiles' rounding, above.
- **Long-term statistics:** still to check after the deploy (12.4).

## Execution model

In order, on `feat/ha-celsius`, one PR. 12.1-12.3 are repository
changes. 12.4 deploys corehub, which needs the owner's go-ahead.

**Completes ahead of Plan 11, as a documented exception** to
`plan-sequencing-discipline`'s contiguous-prefix rule, like Plans 03-05,
09 and 10. The owner decided (2026-12-04) that this plan goes ahead
regardless of Plan 11. Neither depends on the other.

## Subtasks

### 12.1 -- The patch

Scope: `hosts/linux/corehub/home-automation/patches/unit-system-celsius.patch`
(new) and `hosts/linux/corehub/home-automation/home-assistant.nix`.

What: `US_CUSTOMARY_SYSTEM`'s `temperature=` set to
`UnitOfTemperature.CELSIUS`, through `services.home-assistant.patches`,
with a comment pointing here.

Verification: corehub's Home Assistant builds with the patch applied.

Done.

### 12.2 -- Literal temperatures

Scope: `hosts/linux/corehub/home-automation/dashboard/default.nix`.

What: no °F literals were found. The room tiles change from
`round(0) | int` to `round(1)`.

Verification: `.#checks.x86_64-linux.home-assistant-templates`.

Done.

### 12.3 -- The check

Scope: `flake/dev/checks.nix` and `.github/workflows/lint.yaml`.

What: `home-assistant-unit-system`. `us_customary` must resolve to
`US_CUSTOMARY_SYSTEM`, which must be °C, mi, lb, psi, gal and mph, and
68 °F must convert to 20. The check runs in `lint.yaml`'s list of flake
checks that are not hooks.

Verification: the check passes. It also fails with the patch removed,
reporting `{'temperature_unit': '°F'}`.

Done.

### 12.4 -- Deploy and look

Scope: none in the repository; this is corehub at runtime.

What: with the owner's go-ahead, deploy corehub. Then check:

- The thermostat card (setpoints included), the weather card and a
  room sensor read in °C.
- A distance still reads in miles (Sense, Ecovacs or the aviation
  sensors).
- Developer Tools, Statistics: resolve any "unit changed" issue for
  the room sensors.

Verification: `scripts/impacted-hosts.sh --os linux --eval` impacts
corehub only, and its eval passes. The rest is the list above.
