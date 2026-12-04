# Plan 16: Scheduler dashboard for live mode

- **Status:** stub, written 2026-12-04. Small enough to decompose and do
  in one PR once the open questions are answered.
- **Depends on:** nothing.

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

## Open questions

1. **Mode.** Fold it into the tick stat, keep it as its own small stat,
   or drop it (an alert on mode not live could replace it)?
2. **Dependency graph.** The `after` edges exist only in
   `github-ci-exporter.nix`, not in the metrics. A node graph would need
   the dashboard generated from Nix (as corehub's Home Assistant
   dashboards are) or a new exporter metric. Worth it, or skip?
3. **Next 24 hours.** A separate "coming up" table limited to the next
   day, or is sorting the main table enough?

## Outline

1. Edit the dashboard JSON as above.
2. Verification: the JSON check the pre-commit hooks run, corehub
   evaluates (`scripts/impacted-hosts.sh --eval`), and every new query
   returns data against corehub's Prometheus before the change is
   committed.
