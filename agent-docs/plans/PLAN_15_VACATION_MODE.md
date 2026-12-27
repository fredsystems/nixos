# Plan 15: Vacation mode

- **Status:** in progress (activated 2026-12-18). 15.1-15.9 done, and
  the first trip ran 2026-12-23 to 2026-12-26. 15.10, the scheduled
  start it prompted, and 15.11, the check its bug prompted, are in
  review. Completes ahead of Plans 11 and 14, as 12, 13, 16 and 17 did,
  by the owner's decision (2026-12-18); see "Execution model".
- **Depends on:** Plan 06 (house mode) and Plan 13 (lights off on
  leaving).
- **Branch:** `feat/vacation-mode`, one PR for 15.1-15.9;
  `feat/vacation-schedule` for 15.10; `fix/litter-box-flapping` for
  15.11.

## Goal

A house mode for long absences, distinct from an afternoon Away. While on
Vacation the house is empty apart from a cat, so:

- the indoor lights act out a day that looks like the owner's own;
- the alerting pipeline pages only for what the owner could try to fix
  from afar, and HA pushes anything that opens, unlocks or disarms;
- the vacuum runs every day without mopping, and mops the morning he is
  back.

## Background

Read against the code on 2026-12-18.

- **House mode** (`hosts/linux/corehub/home-automation/house-mode.nix`)
  is `input_select.house_mode` with Away, Home and Asleep. Five places
  assume Away is the only absent mode:
  - `house_mode_leave` sets Away whenever the mode is "not Away", so it
    would replace Vacation within 5 minutes.
  - `house_mode_away_arms` arms the alarm on `to: Away` only.
  - `house_mode_home_needs_fred` sends a remote Home back to Away.
  - `house_mode_arrive` only leaves Away.
  - `away.nix`'s three automations trigger on, or check for, Away.
- **Good Night** (`automations.nix`) sets Asleep unconditionally. Run
  from a hotel, it would drop the house out of Vacation. **Good Morning**
  only changes the mode with the owner home, but always turns lights on.
  The daily 05:00 switch to Home in the history is Good Morning.
- **Alertmanager** (`modules/monitoring/master/prometheus.nix`) routes by
  severity to three Pushover receivers. It inhibits only on `NodeDown`
  and `DockerDaemonDown`. The Watchdog route pings healthchecks.io, so an
  inhibited Watchdog would page that the pipeline is dead. There are 138
  Prometheus rules in `alert-rules/*.yaml`, with promtool tests in
  `alert-rules/tests/`, and 13 Loki rules in `loki-ruler.nix`.
- **HA to Prometheus** (`monitoring.nix`) exports a filtered set.
  HA 2026.12.2's exporter has no `input_select` handler; it does export
  `binary_sensor`, `sensor` and `input_boolean`.
- **Recorder:** not configured, so the default 10 days. That left 8
  weekdays and one weekend (Dec 8-18) to model the lights from.
- **Ecovacs** (`ecovacs/default.nix`): `vacuum.elaine`. The integration
  cannot read or write the Ecovacs app's schedules. It does have, all
  disabled by the integration by default and undeclared:
  `select.elaine_work_mode` (vacuum, mop, vacuum_and_mop,
  mop_after_vacuum), `number.elaine_clean_count` and
  `sensor.elaine_error`.
- **Entry signals:**
  - Alarm.com contacts: Front Door, Back Door, Garage Door, Side Garage
    Door, and the Kitchen, Living Room, Master Bedroom, Master Bathroom
    and three Office windows.
  - `lock.front_door` and `cover.garage_door`.
  - Eight Z-Wave NAS-DS01Z door/window sensors, unnamed and in no area.
  - The motion sensors (5 Z-Wave in-wall, 2 Alarm.com) are useless with
    the cat home.
- **Temperature:** the ecobee has `sensor.main_floor_temperature`,
  `sensor.office_temperature`, `sensor.master_bedroom_temperature` and
  `sensor.server_room_temperature`. HA is in Celsius (Plan 12).

### The owner's day, from the light history

Weekdays (8 days, very consistent):

| Phase      | When                       | Lights                                                                                                |
| ---------- | -------------------------- | ----------------------------------------------------------------------------------------------------- |
| Wake       | 04:53-05:01                | Good Morning set (master suite, living room, kitchen, dining, upstairs hall); master bath +3 to 5 min |
| Leave      | 05:37-05:52                | Bedroom off about 05:36 on some days, then all off                                                    |
| Return     | 14:35-15:15 (once 13:08)   | Living room light and lamp, kitchen overhead, dining; master suite 2-5 min later                      |
| Office     | about 15:00, most days     | Office light for 1-4 h                                                                                |
| Back porch | 17:15-19:20, 1-2 times     | 2-3 min each                                                                                          |
| Good Night | 18:31-20:47, usually 19:45 | Everything off at once                                                                                |
| Night      | rare, about 22:00          | Bed lamp or bedroom light, 6-15 min                                                                   |

The one weekend:

- **Saturday:** wake 04:42; living room and kitchen off around 10:16;
  master suite and office on all day; living room and kitchen on again
  at 17:18; Good Night at 21:21.
- **Sunday:** the morning set stays on until 13:49; laundry room
  16:30-19:49; Good Night at 19:49; a night blip at 21:46.

## Decisions

By the owner, 2026-12-18:

- **The house is empty.** The dogs go elsewhere and the cat stays. No
  sitter. Any door, lock, garage or disarm event is worth a push. If
  someone has to be let in, the owner unlocks and disarms remotely, and
  nothing re-arms or re-locks against him.
- **Serious alerts stay**, including the ones he cannot fix from afar
  (SMART, disk, backups, certificates, failed units, OOM, DNS). Only
  noise is muted.
- **Temperature alerts are added and are always on**, not only on
  Vacation: indoor warning below 10 °C, critical below 7 °C; server room
  warning above 30 °C.
- **The thermostat is left alone.**
- **Vacuum:** HA takes over the schedule from the Ecovacs app. Normal
  days: 09:00, vacuum and mop; one pass Monday to Saturday, two passes on
  Sunday. Vacation days: 09:00, vacuum only. The morning of the return,
  vacuum and mop.
- **Arriving home exits Vacation** to Home, with the existing presence
  rules.

Settled in planning:

- **A fourth mode, `Vacation`**, not a toggle on top of Away. A toggle
  could be left on while home and silently mute the alerts; a mode is
  visible in the one selector. `house-mode.nix` gains
  `absent = [ Away Vacation ]`. Every check that today means "armed and
  gone" uses it, and the assertions cover the new value.
- **Muting is opt-in by label.** Every alert rule, Prometheus and Loki,
  carries `vacation: keep` or `vacation: mute`, and a check fails the
  build on a rule with neither. That forces a decision for every new
  alert.
  - A `VacationMode` alert (severity `none`) fires from
    `last_over_time(homeassistant_binary_sensor_state{entity="binary_sensor.vacation_mode"}[6h]) == 1`.
    `last_over_time` keeps the mute through an HA outage of up to 6 hours
    but ends it as soon as HA reports Vacation off.
  - An inhibit rule (no `equal`) targets `vacation="mute"` while it fires.
  - `VacationMode` is routed to a new `null` receiver, before the
    severity routes. Watchdog is `keep`.
- **The simulation is phases, not per-light randomness.** Each day's
  times are chosen at 00:05, and at HA start if today has none yet, into
  `input_datetime` helpers. That makes it survive restarts and shows
  tonight's plan on the dashboard.
  - It runs only on Vacation, and never touches the Front Porch Light
    (it has its own schedule), the Front Door Floodlight or the Server
    Room Light.
  - In Vacation with the owner away, Good Morning skips its lights (the
    simulation owns them) and Good Night does not change the mode. Good
    Night still locks, closes and arms.
- **The return date is `input_datetime.vacation_return`** (date and
  time). It drives the return-day mop and the readiness check. It does
  not end Vacation; arriving home does. *Superseded by 15.10: the pair
  `input_datetime.vacation_start` and `input_datetime.vacation_end`.*
- **Plain Away is unchanged.** Its evening pair stays on until after
  midnight, which does not match an owner who is asleep by 19:45. That
  is noted here but out of scope.

### Alert classification

**Keep:**

- **House and security:** every rule in
  `home-automation-alerts.yaml` and `frigate-alerts.yaml`.
- **Disks and backups:** every rule in `smart-alerts.yaml` and
  `backup-alerts.yaml`; `NodeDiskLow` and `DiskFillPredicted`.
- **Hosts and units:** `NodeDown`, `SystemdUnitFailed`, `ContainerOOM`,
  `DockerDaemonDown`, `ClockSkewDetected`.
- **Remote access and DNS:** `BlackboxProbeFailed`,
  `DnsResolutionFailing`, `BlackboxCertExpiryCritical`,
  `DnsServingStaleAnswers`, `AdGuardHomeDown`,
  `TailscaleKeyExpiryCritical`, `TailscaleBackendNotRunning`,
  `HomePublicIPDrifted`.
- **The alerting pipeline:** `Watchdog`,
  `AlertmanagerNotificationsFailing`, `PrometheusNotificationsDropped`,
  `PrometheusTSDBWALCorruption`, `LogIngestionStopped`, `LokiDown`,
  `AlertmanagerDown`, `PrometheusTargetDown`.
- **Added by this plan:** the new temperature rules and `VacationMode`
  itself.

**Mute:** everything else, including:

- all of `github-alerts.yaml`, `firmware-alerts.yaml`,
  `fail2ban-alerts.yaml`, `sdr-alerts.yaml`, `system-alerts.yaml`'s
  NixOS deploy and reboot rules, and every Loki rule;
- CPU, memory, load and network; container restarting and unhealthy;
  the systemd user units; the GitHub runners;
- `BlackboxSlowProbe` and the 21-day certificate and Tailscale
  warnings (these are listed by the readiness check instead).

## Answers at activation

By the owner, 2026-12-18:

- **The eight unnamed Z-Wave NAS-DS01Z sensors** are probably not valid
  sensors. 15.5 leaves them out and covers the Alarm.com contacts, the
  lock and the garage.
- **A doorbell press** (Reolink) pushes while on Vacation.
- **Plan 15 completes ahead of Plans 11 and 14.**

## Execution model

**15.1-15.9 on `feat/vacation-mode`, in order, one commit each, in one
PR.** 15.1 no longer needs its own early deploy: the owner confirmed the
model from the history already recorded, so the extra history is only
for later trips.

- 15.3 (`modules/monitoring/`) and 15.6 (`ecovacs/`) touch files no
  other subtask touches, so they may run in parallel with 15.4-15.5 and
  15.7, after 15.2 lands.
- 15.7 depends on 15.2 and on the history 15.1 keeps.
- 15.9 deploys corehub and needs the owner.

Completes ahead of Plans 11 and 14, as a documented exception to
`plan-sequencing-discipline`'s contiguous-prefix rule, as Plans 12, 13,
16 and 17 did. Neither depends on this plan, nor this on them.

## Subtasks

### 15.1 -- Keep 60 days of history

Scope: `hosts/linux/corehub/home-automation/home-assistant.nix`.

What: `services.home-assistant.config.recorder.purge_keep_days = 60;`,
with a comment saying why (Plan 15's light model). The database is
188 MB for 10 days, and corehub has 84 GB free.

Verification: corehub evaluates
(`scripts/impacted-hosts.sh --os linux --eval`). After deploy,
`recorder` in Settings shows 60 days.

Done.

### 15.2 -- The Vacation mode

Scope: `house-mode.nix`, `away.nix`, `automations.nix`, the dashboard
files that list modes.

What:

- **The mode:** `modes.vacation = "Vacation"`, appended to the options
  after Asleep. A restored-but-unknown value still falls back to the
  first option, Away. Add `absent = [ modes.away modes.vacation ]`.
- **`house_mode_leave`:** skip when the mode is in `absent`.
- **`house_mode_away_arms`:** trigger on `to: absent`; the conditions
  check `absent`.
- **`house_mode_home_needs_fred`:** goes back to the mode it came from
  if that was Vacation, otherwise Away.
- **`house_mode_arrive`:** fires from `absent`, so arriving exits
  Vacation to Home.
- **The person-indoors push** is unchanged, since it already fires in
  any mode but Home.
- **`away.nix`:** `away_loads_off` also fires on Vacation. The evening
  pair stays Away-only, because the simulation replaces it on Vacation.
- **`automations.nix`:**
  - Good Night's mode change is wrapped in an `if`: not (Vacation and
    Fred known away).
  - Good Morning's light actions are wrapped in an `if`: not (Vacation
    and Fred known away).
- **New helpers:**
  - `binary_sensor.vacation_mode`, a template that is on when the mode
    is Vacation.
  - `input_datetime.vacation_return`, with date and time and no
    `initial`. Renamed to `vacation_end` by 15.10.

Verification:

- `.#checks.x86_64-linux.home-assistant-templates`.
- corehub evaluates.
- A script that sets an undeclared mode still fails the assertion.

Done.

### 15.3 -- Mute the noise

Scope: `modules/monitoring/master/alert-rules/*.yaml` and their tests,
`loki-ruler.nix`, `prometheus.nix`, `meta-alerts.yaml`,
`hosts/linux/corehub/home-automation/monitoring.nix`,
`flake/dev/checks.nix`.

What:

- **Labels:** `vacation: keep` or `vacation: mute` on every rule, per
  the classification above.
- **`VacationMode`:** add it to `meta-alerts.yaml`, using the expression
  in Decisions.
- **Alertmanager:**
  - the inhibit rule;
  - a `null` receiver with no configs, routed for
    `alertname="VacationMode"` before the severity routes.
- **HA export:** add `binary_sensor.vacation_mode` to the exporter's
  `include_entities`.
- **The label check** is a step in the existing
  `prometheus-alert-rules` check (pre-commit and flake check), which
  already reads exactly these files. It fails on any alert rule without
  the label. The Loki rules get `mute` by default where
  `loki-ruler.nix` builds them, so they need no separate check. This
  adds no new script, so `FORCE_ALL_FILES` is unaffected.
- **The firing-alerts sensor:** `fleet-alerts.nix` already drops
  severity `none` and inhibited alerts, so it needs no change.

Verification:

- promtool tests, including a new test that `VacationMode` fires on the
  last sample and holds through a 2-hour gap.
- `amtool config routes test` shows `VacationMode` routed to `null`.
- The label check fails when a rule's label is removed (tried by hand).

Done.

### 15.4 -- Temperature alerts

Scope: `monitoring.nix` (HA export),
`alert-rules/home-automation-alerts.yaml` and its test.

What:

- **Export** the four ecobee temperature sensors.
- **`IndoorTemperatureLow`:** warning below 10 °C for 30 minutes, on any
  of the four sensors. The server room is included, since it is indoors
  too.
- **`IndoorTemperatureCritical`:** critical below 7 °C for 15 minutes.
- **`ServerRoomTemperatureHigh`:** warning above 30 °C for 30 minutes.
- **`IndoorTemperatureUnavailable`:** warning when a sensor has been
  unavailable for 2 hours, since the rules above are blind then. Added at
  implementation.
- All four are `vacation: keep`. The metric is
  `homeassistant_sensor_temperature_celsius`, checked against the live
  exporter's naming.

Verification: promtool tests, and `check-alert-metrics.sh` once deployed.

Done.

### 15.5 -- Pushes while on Vacation

Scope: `hosts/linux/corehub/home-automation/vacation.nix` (new),
`default.nix`.

What, all while the mode is Vacation and all time-sensitive:

- **Any change** of the Alarm.com door and window contacts to open, the
  front door lock to unlocked, the garage cover opening, or the alarm
  disarming.
- **Who did it.** The message names who when the context has a user
  (the owner from the app), otherwise it says "not from Home
  Assistant".
- **A doorbell press.** The Z-Wave NAS-DS01Z sensors are left out.
- **A reminder** if the alarm is still disarmed, or the lock still
  unlocked, 30 minutes later.

Verification: the templates check, and corehub evaluates.

Done.

### 15.6 -- HA owns the vacuum schedule

Scope: `ecovacs/default.nix`, which owns the schedule, so the schedule
lives with the vacuum rather than in `vacation.nix`. Also the
reconciler (`modules/services/home-assistant-reconciler`).

What:

- **Declare** `select.elaine_work_mode`, `number.elaine_clean_count` and
  `sensor.elaine_error`, enabled.
  - The reconciler left integration-disabled entities alone, so it gains
    an `enable` option for a device's entity, tested in its VM test.
    This is its own commit.
- **The work mode is checked first.** If the model does not offer the
  chosen mode, the automation pushes instead of failing silently.
- **One automation at 09:00** sets the work mode and clean count, then
  starts `vacuum.elaine`:
  - On Vacation: `vacuum`, 1 pass. On the return day, if the return
    time is after 10:00, `vacuum_and_mop`, 1 pass (Sunday 2).
  - Otherwise: `vacuum_and_mop`, 1 pass Monday to Saturday, 2 on
    Sunday.
- **A push** when `sensor.elaine_error` reports an error on Vacation.

Owner, at deploy: turn the Ecovacs app's schedule off, and confirm on
the vacuum that `vacuum` mode does not mop.

Verification: the templates check, corehub evaluates, and one supervised
run in each mode.

Done.

### 15.7 -- Presence simulation

Scope: `hosts/linux/corehub/home-automation/presence-simulation.nix`
(new), `default.nix`, the dashboard (a card listing today's plan), and a
new `presence-simulation` flake check, built in `lint.yaml`.

**The plan for each day** is chosen at 00:00:30, and at start only if
the restored plan is not today's. As built, it is not a set of
`input_datetime` helpers: it is one trigger-based template sensor,
`sensor.presence_simulation_plan`. Its state is the date and its
`events` attribute is a sorted list of `{m, on, off}`, where `m` is
minutes after midnight. Trigger-based template entities restore across
restarts, so this survives a restart just as helpers would, with one
entity instead of about fifteen. `R(a, b)` is a uniform random time
between a and b.

**Light sets:**

- **morning:** the Good Morning set, plus Dining Room Light,
  Kitchen Sink Light and Living Room Lamp 2
- **suite:** Master Bedroom Light, Master Bedroom Bed Lamp, Master
  Vanity, Master Bathroom
- **living:** Living Room Light, Living Room Lamp, Kitchen Overhead
  Lights, Dining Room Light

The wake and Good Night windows are wider than the history shows, on
purpose: real days include sleeping in and staying up late (owner,
2026-12-18).

**Monday to Friday:**

- **Wake:** morning on at R(04:45, 05:30); Master Bathroom on 3-6 min
  later.
- **Leave:** all off 35-55 min after the wake, so a late wake moves the
  leave with it.
- **Return:** living and the Entrance Hallway Light on at R(14:30, 15:15);
  suite on 2-5 min later; the entrance off 10-60 min after the return.
- **Office:** on with probability 0.7, 10-30 min after the return, for
  60-240 min.
- **Back porch:** 1 or 2 blips of 2-3 min each, in R(17:00, 19:30).
- **Good Night:** all off at R(19:00, 20:45); on Friday, R(19:45, 21:45).
- **Night blip:** probability 0.15; bed lamp on in R(21:45, 22:30) for
  5-15 min.

**Saturday:**

- **Wake:** morning on at R(04:40, 06:15); Master Bathroom on 3-6 min
  later; office on 5-10 min later.
- **Living,** with Living Room Lamp 2 and the Upstairs Hallway Light,
  off at R(09:45, 10:45); living on again at R(16:45, 17:30).
- **Laundry Room Light:** probability 0.4, on in R(15:30, 17:00) for
  60-180 min.
- **Back porch:** 1 or 2 blips.
- **Good Night:** R(20:30, 22:30).

**Sunday:**

- **Wake:** as Saturday.
- **Midday:** all but the suite off at R(12:30, 14:00), then living on at
  R(14:00, 15:00). The office comes on 0-10 min after the living lights
  and goes off at R(16:30, 18:00), as in the history.
- **Laundry Room Light:** probability 0.5, on in R(15:30, 17:00) for
  60-180 min.
- **Back porch:** 1 or 2 blips.
- **Good Night:** R(19:15, 21:00).
- **Night blip:** probability 0.3.

**Rules:**

- **Every minute while on Vacation,** one automation works out from
  today's events up to now which lights should be on, and switches any
  that differ. It reconciles state rather than replaying events, so a
  restart, a missed minute or a light that did not respond is corrected
  a minute later. This replaces "skip past actions at start". The cost:
  on Vacation a light switched by hand changes back within a minute.
- An assertion fails the build if a light that is not declared is named,
  or if the Front Porch Light, the Front Door Floodlight or the Server
  Room Light is.

The owner confirmed the weekend model from the one weekend recorded
(2026-12-18). The 60-day history from 15.1 is for re-tuning before a
later trip, not this one.

Verification:

- The templates check, and corehub evaluates.
- The `presence-simulation` check draws 400 plans for each weekday with
  jinja2. Each must be sorted and use only the set's lights; wake and
  Good Night must fall in their windows; everything must be off just
  after Good Night and at midnight; workdays must be dark at noon and
  weekends lit at 09:00; and there must be at least 20 distinct wake and
  Good Night times. Narrowing a window in the check makes it fail.

Done.

### 15.8 -- Readiness check on entering Vacation

Scope: `vacation.nix`.

What: on becoming Vacation, one push that lists:

- whether `input_datetime.vacation_return` is in the future;
- doors and windows not closed, the lock not locked, the garage not
  closed, the alarm not `armed_home`;
- any `vacation: keep` alert firing now, plus any of
  `TailscaleKeyExpiringSoon`, `TailscaleAuthKeyExpiringSoon` and
  `BlackboxCertExpiringSoon`, which are muted while away. These come
  from the Alertmanager API, as in `fleet-alerts.nix`;
- a reminder to empty the vacuum's dirty-water tank and fill the clean
  one.

It says "Ready" when nothing is listed.

Verification: the templates check, and corehub evaluates. *Not enough:
the contact half of the list was discarded by Jinja for the whole of the
first trip, and nothing here would have shown it. See 15.11.*

Done.

### 15.9 -- Deploy and rehearse

Scope: none in the repository; this is corehub at runtime.

What, with the owner's go-ahead: deploy corehub, the only host the
branch changes. Then:

- **Owner, once:** turn off the Ecovacs app's schedule, or 09:00 cleans
  twice. Check that the dashboard shows `select.elaine_work_mode` with a
  `vacuum` option, then watch one vacuum-only run to confirm the mop
  stays dry.
- **Choose Vacation by hand while home.** Expected:
  - the readiness push arrives;
  - `VacationMode` fires and a muted test alert is inhibited in Karma;
  - opening a door pushes;
  - running the simulation automation's actions turns lights on.
- Choose Home, which ends the mute.
- **For the trip:** Vacation arms the indoor cameras and the door pushes
  at once, so choose it after leaving the house (Away turns to Vacation
  from the phone), or expect his own exit to push. *15.10 replaced this
  with a scheduled start.*
- After he leaves for the trip, arriving home ends Vacation.

Verification: the list above.

Done. The trip ran 2026-12-23 13:20 to 2026-12-26 15:11.

### 15.10 -- A scheduled start, after the first trip

Scope: `vacation.nix`, `dashboard/security.nix`, two references in
`ecovacs/default.nix`.

**Why.** The first trip worked, but showed two things (owner,
2026-12-27):

- **The return date was stale.** At the 12-23 restart
  `input_datetime.vacation_return` restored to `2026-12-18 00:00`, the
  day the helper was built. The owner noticed and fixed it by hand; had
  he not, the readiness check would have said so and the return-day mop
  would have been wrong. A single helper holding whatever was last used
  has no idle state to show.
- **Choosing Vacation by hand is the step most likely to be missed.** He
  left at 12:58, `house_mode_leave` set Away at 13:03, and Vacation was
  selected at 13:20 -- 17 minutes in plain Away, and only because he
  remembered.

**What.**

- **A window, not a return date:** `input_datetime.vacation_start` and
  `input_datetime.vacation_end` (`vacation_return` renamed; no entity
  registry entry to clean up, since YAML helpers have no unique ID).
- **Three states**, as `sensor.vacation_schedule_state`: `idle`,
  `pending`, `active`. Active is the house mode itself, so there is no
  second source of truth for "on vacation"; `input_boolean.vacation_scheduled`
  is the only writable bit.
- **A live proposal while idle.** `vacation_defaults_refresh` keeps the
  pair at start now + 30 minutes, end start + 24 hours. The two halves
  have independent rules, so neither throws away the other's edit: the
  start is time-critical (it has to leave enough time to get out of the
  house) and is rewritten once it is under 20 minutes away; the end is
  only a suggestion and is rewritten solely when it no longer follows the
  start. That is what lets the pickers be the live helpers with no draft
  to add and commit. The one edit the refresh overrides is a start under
  20 minutes, which `vacation_save` already serves better by treating a
  start already due as "I am leaving now".
- **`input_button.vacation_save`** freezes the window; it rejects one
  whose end does not follow its start or has already passed. A start
  already due is not an error -- it means "I am leaving now".
- **`input_button.vacation_cancel`** clears the schedule, and ends a
  running Vacation (to Home if the owner is home, otherwise Away).
- **`vacation_activate`** arms at the start, but only once the mode is
  Away: `house_mode_leave` already debounces 5 minutes outside the home
  zone, so that is not duplicated. Still home at the start time leaves
  the schedule pending and arms on leaving instead, with one push saying
  so.
- **`vacation_prearm`** pushes 10 minutes before the start with the
  readiness report and, leading it, whether the start would fail. Saved
  with less lead than that, the warning goes out on the Save instead,
  because the time trigger only registers a listener for a time still in
  the future.
- **One readiness check, two phases.** `script.vacation_readiness` takes
  a `phase` of `prearm` or `entry` and returns its findings. The lock,
  the garage and the alarm are only checked on `entry`: ten minutes
  before leaving the owner is still inside, so naming any of them would
  be noise on every trip.
- **The Security tab** gains a Vacation section with three faces keyed
  on the state sensor, using per-card `visibility`. Before the start
  both halves are editable; once it is running, only the return time is.

Verification:

- `.#checks.x86_64-linux.home-assistant-templates`, which caught a
  nested `{{ }}` in the shared problems expression.
- Every new trigger, condition and action list, and the script,
  validated against Home Assistant 2026.12.3's own schemas.
- The pushes and the dashboard summary rendered under fake states, which
  caught `{%-` eating the space in "It starts ...".
- `scripts/impacted-hosts.sh --os linux --eval`: corehub only, clean.

### 15.11 -- Check what the readiness report actually says

Scope: `flake/dev/ha-templates-check.py`,
`flake/dev/vacation-readiness-check.py`, `flake/dev/checks.nix`,
`.github/workflows/lint.yaml`.

**Why.** 15.8's report gathered the eleven door and window contacts into
a list inside a `{% for %}`, which Jinja scopes to the loop and discards
at `{% endfor %}`. Every readiness report since it was written therefore
reported the lock, the garage, the alarm and the alerts -- those sit in
`if` blocks, which are not a new scope -- and never a door or a window.
The first trip's "Closed, locked and armed" push could not have said
otherwise. The house was in fact sealed, confirmed afterwards from the
contacts' own history, so the reassurance was true but unearned.

Nothing caught it. Home Assistant raises no error and logs no warning
for a discarded accumulator, `check_config` does not render templates,
and the templates check only parsed them. A check that parses is not a
check that the answer is right.

**What.**

- `ha-templates-check.py` rejects the shape anywhere in the generated
  configuration or the dashboards: an assignment inside a loop whose
  target name also appears in its own value. Self-reference is the test,
  so a loop-local temporary -- legitimate and common -- still passes.
- A new `vacation-readiness` check renders the deployed
  `script.vacation_readiness` problem list under fabricated states and
  checks its answers: both phases with the house shut, the phase gating
  of the lock, the garage and the alarm, a contact that reads neither
  `on` nor `off`, a return time in the past and unset, Alertmanager
  unreachable, and an alert firing. It also walks every contact the
  template loops over and requires each to reach the list, which is the
  regression test for the bug itself.

Verification: both checks pass; with the namespace reverted, both fail
-- the templates check naming `p`, the readiness check naming each
missing contact. `scripts/impacted-hosts.sh --os linux --eval`: corehub
only, clean.
