# Plan 12: Home Assistant in Celsius, otherwise US customary

- **Status:** stub, written 2026-12-04. Decompose at activation.
- **Depends on:** Plan 06 (Home Assistant on corehub).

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

## Open questions

1. **Tracking.** Home Assistant's two fixed systems are deliberate, so
   upstream is unlikely to change. Register the patch in
   `tracked-upstream-fixes.json` like noctalia's (it is not a bug, and
   there may be nothing to track), or carry it as a permanent local
   patch with a comment?
2. **The ecobee itself.** The thermostat's own display has its own
   unit setting, outside Home Assistant. Change it to Celsius too?
3. **Noctalia.** Its patch is on `fix/noctalia-celsius-imperial`,
   unmerged as of this writing. Merge order between the two does not
   matter; they share nothing.

## Outline

1. The patch, as `home-automation/patches/unit-system-celsius.patch`,
   added through `services.home-assistant.patches` with a comment
   pointing here.
2. Convert any literal °F values found by the grep above.
3. A check that fails if the patched value is not Celsius at runtime:
   extend the corehub template-parse check, or a NixOS VM test that
   reads `hass.config.units` through the API (the reconciler's VM test
   already runs Home Assistant).
4. Verification: `scripts/impacted-hosts.sh --eval`, then the
   thermostat card, the weather card and a room sensor read in °C, and
   a distance (Sense, Ecovacs or the aviation sensors) still reads in
   miles.
