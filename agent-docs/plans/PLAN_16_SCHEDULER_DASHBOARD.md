# Plan 16: Scheduler dashboard for live mode

- **Status:** pending merge (activated 2026-12-05), ahead of Plans 11,
  14 and 15 by the owner's decision; see "Execution model".
- **Depends on:** nothing.
- **Branch:** `feat/scheduler-ops-dashboard`, one PR.

## Goal

Turn `modules/monitoring/master/dashboards/github-scheduler.json` from
a dry-run evaluation dashboard into an operations one: what is wrong,
what is running, what runs next. The scheduler went live on 2026-12-03
(`github_scheduler_mode{mode="live"}`); the dashboard predates that.

## Background

State on 2026-12-04: 76 valid tasks, mode live, 11 occurrences finished
since going live, all `success`, nothing in progress.

Panels today:

| Panel                                         | Live-mode value                      |
| --------------------------------------------- | ------------------------------------ |
| Mode                                          | constant "live"                      |
| Jobs watched                                  | useful, rarely changes               |
| Not schedulable                               | useful                               |
| In progress                                   | useful                               |
| Last scheduler tick                           | useful                               |
| GitHub skipped (24h)                          | dry run only, always 0               |
| Scheduled jobs (table)                        | useful; two dry-run columns          |
| How late GitHub's own scheduled run was       | dry run only, frozen                 |
| Occurrences in progress, by state             | mostly empty                         |

The exporter (`github-ci-exporter/src/scheduler/metrics.rs`) publishes
metrics the dashboard does not use: `last_lateness_seconds` (how late
the scheduler itself started an occurrence), `last_attempts`,
`current_attempts`, `last_finish_timestamp_seconds`, `in_flight` and
`max_in_flight_per_owner` (per-owner concurrency cap, 5), and
`waiting_on_dependency`. Every outcome value is published as 0 or 1, so
outcome history is queryable over a range.

`GitHubScheduleStillPresent` (`github-alerts.yaml`) already alerts when
a workflow keeps its own `schedule:` block in live mode, so the table's
"GitHub schedule" column is redundant with an alert.

## Proposed changes

Remove (owner's list):

- the "GitHub skipped (24h)" stat;
- the table's "GitHub lag" and "GitHub schedule" columns;
- the "How late GitHub's own scheduled run was" bar gauge.

Also remove or fold:

- **Mode.** Fold into "Last scheduler tick" as a red background when
  mode is not live, or keep only as a small red-when-not-live stat.
- **"Next run" and "Next in"** are the same query with two units. Keep
  one column showing relative time, with the absolute time on hover.
- The dry-run wording in the descriptions (`observing`,
  `observed_*`).

Add:

- **A "Problems" stat** in place of GitHub skipped: tasks whose last
  outcome is `failure`, `cancelled`, `gave_up`, `rejected`, `missed`,
  `run_missing` or `unresolved`, red when above zero.
- **Table columns:** "Started late by" (`last_lateness_seconds`, which
  replaces GitHub lag with the scheduler's own lateness), "Duration"
  (`last_finish - last_start`), "Attempts" (`last_attempts`, highlighted
  above 1).
- **Links from the table:** each row to
  `https://github.com/<org>/<repo>/actions/workflows/<workflow>`, so a
  failure is one click from its runs.
- **Default sort by severity**: problems first, then in progress, then
  by next run. 76 rows are otherwise a scroll.
- **Variables** for owner and repository, and a "problems only"
  toggle.
- **Outcome history**: a state timeline of `last_outcome` per task over
  the dashboard's range (7 days default), so a job that failed and then
  recovered is still visible.
- **Concurrency**: in-flight runs per owner against
  `max_in_flight_per_owner`, and the number waiting on a dependency,
  as a time series. It replaces the in-progress-by-state panel and
  shows whether the Sunday fan-out is held up by the cap or by `after`.
- **Firing scheduler alerts**: an alert list panel filtered to
  `GitHubScheduler*`.

## Decisions

Answered by the owner on 2026-12-05:

1. **Mode** is folded into "Last scheduler tick": when the scheduler is
   not live the stat shows `DRY RUN` or `OFF` on red in place of the
   tick age.
2. **Dependency graph:** skipped. The concurrency panel's "waiting on
   an upstream job" line covers the operational question. A graph would
   need a new exporter metric or a Nix-generated dashboard, and would be
   its own plan.
3. **Next 24 hours:** no separate table. The severity sort is enough.

## Execution model

One commit, on `feat/scheduler-ops-dashboard`, alongside two unrelated
changes on the same branch (Plan 13's status and a Home Assistant link
on corehub's landing page).

**Completes ahead of Plans 11, 14 and 15, as a documented exception**
to `plan-sequencing-discipline`'s contiguous-prefix rule, as Plans 12
and 13 did. The owner decided (2026-12-05) that this plan goes ahead
regardless. It depends on none of them.

## As built

Everything under "Proposed changes", with these differences:

- **Firing scheduler alerts** is a table over Prometheus's `ALERTS` and
  `ALERTS_FOR_STATE`, not Grafana's alert list panel. The rules are
  Prometheus-managed, the table could be checked against corehub's
  Prometheus before committing, and it adds an "Active since" column.
  The filter is `GitHubScheduler.*|GitHubScheduleStillPresent`.
  `GitHubScheduledWorkflowStale` also matches `GitHubSchedule*`, but it
  watches GitHub's own crons, not the scheduler, so it is left out.
- **Severity sort** uses a visible Status column (`problem`, `running`,
  `ok`). Its value is `severity * 1e10 + next due`, so a single
  ascending sort gives problems, then in progress, then next run.
  Grafana's `sortBy` sorts on one column only.
- **"Problems only"** (the `Show` variable) also lists tasks that are
  not schedulable, since both mean something is wrong. The Problems stat
  counts outcomes only, as proposed.
- **Outcome history** shows only tasks with an outcome other than
  success somewhere in the range. With every task it would be 76 rows of
  green. Dry-run `observed_*` outcomes do not qualify a task, but they
  are drawn for tasks that do.
- **Concurrency** splits waiting into "waiting on an upstream job"
  (`waiting_on_dependency`) and "waiting for a slot" (phase `waiting`
  without it). It also pads each owner's in-flight count with 0,
  because the exporter emits no series for an owner with nothing in
  flight.
- **"Next occurrence"** stat (when the next task is due) fills the slot
  the removed "GitHub skipped" stat left.
- **Next run** is relative. The absolute time is a hidden field shown
  as the cell's tooltip (`custom.tooltip.field`, Grafana 13).
- The default range is 7 days.

## Verification

- Every query returned data from corehub's Prometheus on 2026-12-05,
  with both values of `Show`. "Problems only" was checked against
  real rows by temporarily counting `success` as a problem: 14 rows,
  all with Status `problem`. The outcome timeline, run as a 7-day
  range query, picked up `nixos-flake-input-watch`, which had a real
  `failure` in that window.
- Pre-commit hooks (check-json, prettier) pass.
- `scripts/impacted-hosts.sh --os linux --eval` shows that only
  corehub is affected, and it evaluates.
