# Plan 09: Release sync for nixpkgs and home-manager

- **Status:** complete (merged 2026-12-01, #3078), ahead of Plans 02,
  06, 07 and 08 by the owner's decision; see "Execution model". Started
  2026-11-30.
- **Branches:** 9.1 in `fredsystems/flake-update-action` (#63, released
  as v3.1.0); 9.2-9.8 on one branch here, `plan09/release-sync`, and one
  PR.

## Goal

When nixpkgs-unstable and home-manager master move to a new release, get
them onto it in one PR that merges without anyone noticing the deadlock,
and never open two PRs carrying the same bumps.

Home Manager warns whenever its release (`release.json`) differs from
nixpkgs' (`lib.trivial.release`), and CI fails on any evaluation warning.
So once one of the two moves to the next release, an update PR for it
fails on its own until the other catches up, and then each PR still fails
alone while passing together.

## Background

Each branch bumps its release once every six months. On `master`,
nixpkgs always goes first (`lib/.version`: 2025-11-24, 2026-05-24,
2026-11-24) and home-manager follows 2-6 days later. But we track
nixos-unstable, which lags nixpkgs `master` by 2-8 days, so on the
branches we actually consume the order varies:

| Release | home-manager prepares | nixos-unstable has it | First        | Wait     |
| ------- | --------------------- | --------------------- | ------------ | -------- |
| 26.05   | 2025-11-26 17:16      | 2025-11-28 07:00      | home-manager | 1.6 days |
| 26.11   | 2026-05-30 00:01      | 2026-06-01 21:00      | home-manager | 2.9 days |
| 27.05   | 2026-11-30 16:24      | 2026-11-28 16:00      | nixpkgs      | 2.0 days |

Times are UTC. home-manager's are its "prepare" commit on `master`.
nixos-unstable's are the first hour `channel_revision` on
`prometheus.nixos.org` names a revision containing the `lib/.version`
bump. Either input can be the one that crosses first, so the design must
not assume an order.

In the 27.05 cycle, `update-nixpkgs` (#3033) failed from the day
nixos-unstable moved, `update-home-manager` (#3065) failed from the day
home-manager prepared 27.05, and they only merged once both were merged
by hand into one branch.

A cycle has two phases:

1. **Waiting.** One input is on the new release and the other's upstream
   is not yet. No combination of revisions passes; the only correct
   outcome is a PR that fails and says what it is waiting on.
2. **Deadlock.** Both upstreams are on the new release. Each single-input
   PR fails against `main`, and the two together pass. This is the phase
   automation fixes.

The stable side already has a fix: Renovate moves `nixpkgs-stable`,
`home-manager-stable` and the rest as one group, and the
`stable-channel-consistency` check keeps them on one release. This plan
covers only the two unstable inputs.

## Decisions

### Couple only when the releases differ

The two inputs are updated separately, exactly as today, whenever their
releases match, which is about 50 weeks a year. A home-manager-only
breakage must not block nixpkgs (or the reverse) outside a release cycle,
which is what always grouping them would do.

### The controlling PR

The first update PR whose bump would leave the two releases different
becomes the **controlling PR** for the pair: it gets the `release-sync`
label and a title saying what it is doing. It keeps its own branch
(`update-nixpkgs` this cycle, but whichever input crosses first), so
nothing is closed and reopened to hand control over.

The lock is the label itself: an open PR labelled `release-sync` exists or
it does not. No lock state is stored anywhere else, so merging the PR
releases it, closing it by hand releases it (the next run recreates it if
the releases still differ), and anyone can see it in the PR list.

### The partner joins only once it matches

The controlling PR updates its own input, and adds the partner only once
updating the partner would make the two releases equal. While waiting,
the partner is not in the PR, so the partner's ordinary updates (still
the old release, so matching `main`) keep opening, passing and merging as
normal, and nothing conflicts. Each branch only moves forward, so once the
partner's update would cross, every later one would too; from then on it
goes into the controlling PR.

### One rule, at update time

Every update of either input, whatever started it (the weekly matrix, the
watch's dispatch, a manual `single_input`), goes through one decision in
`update-flakes.yaml`, from four release strings (each input on `main` and
at its upstream head) and the open update PRs:

1. **Releases match** after updating the trigger input alone: a normal
   single-input PR, with nothing new passed to the action. If that PR is
   the controlling PR (`main` caught up some other way), the label is
   removed.
2. **Releases differ, no controlling PR:** the trigger's PR becomes the
   controlling PR, with the partner added if its upstream release matches.
3. **Releases differ, a controlling PR exists:** refresh the controlling
   PR (its own input, plus the partner if they would match) and open
   nothing new.

In 2 and 3, any other open single-input PR for an input the controlling
PR now updates is closed, with a comment linking the controlling PR, but
only after the controlling PR's push succeeded. That covers a normal
`update-home-manager` PR that was already open when home-manager crossed:
the watch refreshes it as stale, the refresh would cross, and it would
otherwise become a copy of the controlling PR.

Titles (also the commit message, without the backticks):

- Waiting: `` chore(flake/nixpkgs): release sync to `27.05`, waiting on home-manager ``
- Complete: `` chore(flake/nixpkgs+home-manager): release sync to `27.05` ``

### The pair serialises

The weekly run updates every input in parallel, so both inputs of the
pair can reach step 2 in the same minute and each try to become the
controlling PR. Matrix entries in a sync group share one concurrency
group (`update-flake-<group>`, `cancel-in-progress: false`): the first
becomes the controlling PR, and the second finds the label and refreshes
it, a no-op when it has nothing new. GitHub keeps only the newest pending
run in a group, so a burst of dispatches can cancel an older pending one;
that loses nothing, because each run recomputes from `main` and the
upstream heads.

### Where it is declared

A top-level `release_sync` list in `.github/flake-input-policy.json`, one
group per pair, each naming how to read its inputs' release:

```json
"release_sync": [
  {
    "group": "nixpkgs-home-manager",
    "inputs": {
      "nixpkgs": { "file": "lib/.version" },
      "home-manager": { "file": "release.json", "jq": ".release" }
    }
  }
]
```

`modules/monitoring/master/flake-input-policy-rules.nix` imports this file
into corehub's Prometheus rules but reads only `defaults` and
`inputs.*.max_age_days`, so the new key must leave corehub's closure
unchanged; 9.2 verifies that.

### The watch needs no change

`flake-input-watch.yaml` dispatches `update-flakes` with `single_input` for
a moved input, and the rule above routes that run. When home-manager
crosses with no update PR of its own, the watch dispatches it and the run
refreshes the controlling PR; that is the hour-scale resolution of the
deadlock. Once the controlling PR carries home-manager, the watch sees
home-manager moved with no `update-home-manager` PR and dispatches it once
per upstream revision (retried after 6 hours); each such run is a no-op
refresh. That is a few redundant runs in a phase that lasts hours, not a
reason to teach `scripts/flake-watch.sh` about other branches' locks.

### Alerts: no new alert

`FlakeInputUpdateStuck` already fires for an update PR open more than 3
days with failing checks, so it fires on a controlling PR that waits that
long. None of the last three cycles waited that long (the longest was
2.9 days), so it fires only on an unusually long wait, which is the
signal wanted ("nixpkgs is held, waiting on home-manager"). No separate
"controlling PR open too long" alert is added, and `FlakeInputUpdateStuck`
is left unchanged (owner's decision, 2026-11-30).

### Proven against the last three cycles before it ships

A real cycle comes only every six months, so the design is replayed
against the 26.05, 26.11 and 27.05 cycles (9.4-9.6) before 9.7 wires the
workflow. The replay drives the **real** decision code
(`release-sync.sh decide`, and `flake-watch.sh plan` and `merge` for the
watch), not a model of it. Only what GitHub and CI do between those calls
is simulated. The upstream history is fetched once and committed as
fixtures, so the replay is offline, deterministic and part of the test
suite, and a change that breaks the 27.05 outcome fails pre-commit, not
the next release.

It assumes today's pipeline (hourly watch, weekly run) for all three
cycles, although the watch only exists since 2026-11-11 (Plan 03), and
assumes every bump of either input classifies as `source`, which it
always does for these two.

The watch is not really hourly. From 2026-11-12 to 2026-11-30 it ran 58
times on its schedule, a median of 8.1 hours apart (longest gap 12.3
hours): GitHub drops most of its scheduled runs. Every cycle is therefore
replayed twice: on the ideal schedule (every hour at :17, and the weekly
run at Sunday 05:00) and on the observed one (the real run start times of
`flake-input-watch` over the 27.05 window, with the same gap pattern
shifted onto the older windows). CI is modelled as the measured time from
an `update-*` PR's last push to its merge, median 20 minutes over the 133
merged in November 2026, and the replay is also run with that set to the
90th percentile (98 minutes).

## Execution model

9.1 is in another repository and can run alongside 9.2-9.6. In this
repo, strictly in order: 9.2 (the decision reads the policy shape), 9.3,
9.4 (the fixtures do not depend on 9.3 and may be done alongside it), 9.5,
9.6, then 9.7, which also needs 9.1 released, then 9.8. Subtasks 9.2-9.8
are one commit each on `plan09/release-sync`.

**9.6 is a gate.** If the replay shows a cycle where the outcome is wrong
(more than one PR moving the same input, a PR merged with mismatched
releases, or the pair not merged by the end of the window), stop and
revise "Decisions" with the owner before 9.7. The workflow is not wired
on a design the replay rejects.

The behaviour cannot be exercised live until the next release cycle (late
May 2027). So the decision is a pure, tested function (9.3); it is
replayed against real history (9.4-9.6); the workflow logs its decision
on every run (9.7); and on a normal week the workflow must be
indistinguishable from today's.

**Completes ahead of Plans 02, 06, 07 and 08, as a documented
exception** to `plan-sequencing-discipline`'s contiguous-prefix rule, as
Plans 03-05 did. Plans 02, 06 and 08 are in progress and 07 is a stub on
hold, so none can be renumbered; the owner decided (2026-11-30) that this
plan completes regardless, because nothing in it depends on those plans
or the other way round.

## Subtasks

### 9.1 -- flake-update-action: extra inputs and title override

Scope: `fredsystems/flake-update-action`: `action.yml`, `README.md`,
`CHANGELOG.md`.

What: new optional inputs, each defaulting to today's behaviour:

- `extra-dependencies` (space-separated, default empty): updated in the
  same `nix flake update` call as `dependency`.
- `pull-request-title` and `commit-message` (default empty, meaning
  today's generated strings).

Change detection becomes "did `flake.lock` change" (`git diff --quiet --
flake.lock`) instead of "did `dependency`'s revision change", so a refresh
where only an extra input moved still pushes. The compare-commits step
runs only when `dependency` itself moved. The body gains one line per
extra input that moved: `` also updates `<input>` `<old>` -> `<new>` ``
with a compare link (from the before and after `flake.lock`, by `jq`). The
branch stays `<prefix><dependency>`.

Deliverable: the change, README entries for the three inputs, a
CHANGELOG entry, and a `v3.1.0` tag.

Verification: the repo's own pre-commit and CI; a run with only
`dependency` set produces the same commit message, title, branch and body
as `v3.0.4`.

Prohibitions: do NOT change any default; do NOT rename the branch scheme;
do NOT start 9.2.

Stop: report the release tag and SHA; await review.

**Done:** fredsystems/flake-update-action#63, released as `v3.1.0` at
`faf70d1e`. No CHANGELOG entry: that file stopped at 2.0.1 in 2023 and the
repo's releases are GitHub releases, so the release notes carry it.

### 9.2 -- Policy: the `release_sync` key

Scope: `.github/flake-input-policy.json`,
`scripts/check-flake-input-policy.sh`, `scripts/tests/flake-watch-test.sh`
(the validator's tests live there).

What: add the `release_sync` group shown under "Where it is declared",
with a `$comment` saying what it does and pointing at this plan. The
validator accepts `release_sync` as a top-level key and fails on:

- a group without a string `group` or with a duplicate `group`;
- a group with other than exactly two inputs;
- an input that is not a root input in `flake.lock`, or that appears in
  more than one group;
- an input whose effective policy is not `auto`;
- a `file` that is empty, absolute, or contains `..`; a `jq` that is not
  a string;
- any other key in a group or an input entry (besides `$comment`).

Deliverable: the policy entry, the validator rules, and one failing
fixture per rule plus a passing one.

Verification: `nix build .#checks.x86_64-linux.pre-commit-check`;
`scripts/check-flake-input-policy.sh`; `scripts/impacted-hosts.sh --os
linux` reports corehub not impacted (the rules file is unchanged).

Prohibitions: do NOT touch `flake-input-policy-rules.nix`; do NOT touch
the workflows; do NOT start 9.3.

Stop: report files changed and verification results; await review.

**Done:** corehub's generated rules file is byte-identical before and
after.

### 9.3 -- `scripts/release-sync.sh`

Scope: `scripts/release-sync.sh`, `scripts/tests/release-sync-test.sh`,
`scripts/tests/fixtures/release-sync/`, `flake/dev/checks.nix` (a check
and a hook for the test, alongside `flake-input-watch`'s).

What: two subcommands, in the style of `scripts/flake-watch.sh` (IO
separate from decisions, the decisions tested):

- `releases --policy FILE --group NAME --main-lock FILE --upstream-lock
  FILE`: for each input in the group, read its release on both locks
  from its locked GitHub node (`nix flake prefetch --json
  github:<owner>/<repo>/<rev>` for the store path, then `file` and `jq`),
  whitespace trimmed. Prints `{"main": {<input>: <release>}, "upstream":
  {...}}`. `RELEASE_SYNC_PREFETCH` overrides the prefetch command for
  tests.
- `decide --policy FILE --group NAME --trigger INPUT --releases FILE
  --open-prs FILE`: `--open-prs` is `gh pr list --json
  number,headRefName,labels,isCrossRepository`. Prints `{"mode":
  "normal"|"sync", "primary", "extras": [], "label": "add"|"remove"|null,
  "title", "commit_message", "close": [<number>], "release", "waiting_on"}`
  per the rule under "One rule, at update time". Cross-repository PRs are
  ignored. `mode: normal` sets `title` and `commit_message` to null so the
  action's defaults apply.

Deliverable: the script and tests covering, for `nixpkgs` and
`home-manager` with releases `26.11` / `27.05`:

1. Normal week, either trigger: normal, no extras, no label.
2. nixpkgs crosses, no controlling PR: sync, primary nixpkgs, no extras,
   label add, waiting on home-manager.
3. Waiting phase, home-manager trigger, controlling PR open: normal
   `update-home-manager`.
4. home-manager crosses, controlling PR open: sync, primary nixpkgs,
   extras home-manager, complete title.
5. As 4, with an open `update-home-manager` PR: also closes it.
6. home-manager crosses first: the mirror of 2.
7. Both triggers of a weekly run in sequence: the second's output
   refreshes the first's controlling PR.
8. Controlling PR open, `main` already matching: normal, label remove.
9. Both upstreams crossed, no PR open: sync with the partner included.
10. As 9, with the partner's own update PR open: also closes it.
11. A cross-repository PR labelled `release-sync` is not the controlling
    PR.

Plus `releases` against fixture source trees, including a release file
with a trailing newline.

Verification: `bash scripts/tests/release-sync-test.sh`; `nix build
.#checks.x86_64-linux.pre-commit-check`; `shellcheck`.

Prohibitions: do NOT call `gh` or `nix flake update` from `decide`; do NOT
touch the workflows; do NOT start 9.4.

Stop: report files changed and test output; await review.

**Done:** 22 assertions. 9.7's first dry run found that `releases` read
`nix flake prefetch` with `2>&1`, so nix's progress line for an uncached
source broke the JSON; fixed on the branch, and the test's fake prefetch
now writes the same progress to stderr.

### 9.4 -- Replay fixtures from real history

Scope: `scripts/release-sync-replay-fetch.sh`,
`scripts/tests/fixtures/release-sync/replay/`.

What: a script, run by hand and never in CI (it needs the network), that
writes one fixture per cycle (`26.05.json`, `26.11.json`, `27.05.json`)
and one `schedule.json`:

- **Window:** from 7 days before the earlier of the two crossings to 7
  days after the later one.
- **Bump commits:** nixpkgs `lib/.version` (`2493002b`, `a2e55e31`,
  `d5c5e2c7`) and home-manager "prepare" (`84335911`, `94875306`,
  `8773bc13`), as full SHAs.
- **nixpkgs timeline:** every revision `channel_revision{channel=
  "nixos-unstable"}` names in the window (`prometheus.nixos.org`
  `query_range`, step 1h), with the first hour it is seen and its release:
  new if the GitHub compare from the bump commit to it is `ahead` or
  `identical`, else old.
- **home-manager timeline:** every commit on `master` in the window (the
  commits API with `since` and `until`), with its committer time and its
  release, by the same compare against the prepare commit.
- **Start state:** each input's upstream head at the window start.
- **`schedule.json`:** the start times of every scheduled
  `flake-input-watch` run from 2026-11-12 to 2026-11-30 (`gh run list
  --event schedule`), as offsets from the first; and the CI durations
  (median and p90 of last push to merge, 20 and 98 minutes), with the PR
  count and date range they were measured over.
- **27.05 actual outcome:** open, close and merge times of #3033 and #3065,
  for the report's comparison.

Each file records the queries it came from and the fetch date. Output is
sorted JSON, so a re-fetch diffs cleanly.

Deliverable: the script and the committed fixtures.

Verification: a second fetch produces identical files; the first new
revision in each timeline matches the times in "Background".

Prohibitions: do NOT fetch at test time; do NOT hand-edit a fixture; do
NOT start 9.5.

Stop: report the fixtures' crossing times and sizes; await review.

**Done:** crossings match "Background". The 27.05 window ends a week after
the fetch, so all history stops at a fixed `DATA_UNTIL`
(2026-11-30T21:00:00Z), recorded per fixture as `data_until`; the replay
treats each upstream as unmoved after it, and a re-fetch reproduces the
files.

### 9.5 -- Replay simulator and invariants

Scope: `scripts/release-sync-replay.sh`,
`scripts/tests/release-sync-replay-test.sh`, `flake/dev/checks.nix` (a
check and a hook for the test).

What: a discrete-event replay of one cycle fixture on one schedule with
one CI duration (`--cycle`, `--schedule ideal|observed`, `--ci-minutes`).
The harness only moves data between the real scripts and a simulated
GitHub; it makes no decision itself.

- **State:** `main`'s two locked revisions; the open PRs (number, branch,
  the revision each moves, labels, title, last-push time); the watch's
  status file.
- **Upstream:** each input's head at time T, from the fixture.
- **Watch run** at each schedule tick: build `heads`, `open-prs` and
  `pr-revs` from state, call the real `scripts/flake-watch.sh plan`, give
  every candidate kind `source` on both OSes, call the real `merge`, and
  run update-flakes for each dispatched input.
- **Weekly run** at Sunday 05:00 UTC: update-flakes for both inputs, one
  after the other (the concurrency group).
- **update-flakes run** for input T: releases from `main` and the upstream
  heads, the real `scripts/release-sync.sh decide`, then apply its output
  as 9.7's workflow will: create or refresh `update-<primary>` moving
  `primary` and `extras` to their upstream heads (no push if unchanged),
  add or remove the label, set the title, then close the listed PRs.
  A normal-mode run for an input with nothing new does nothing.
- **CI:** a PR's checks finish `--ci-minutes` after its last push and pass
  if and only if `main` plus the PR's revisions has equal releases. A
  passing PR merges and `main` takes its revisions; a failing one stays
  open until refreshed.

Invariants, checked after every event; a violation fails the replay with
its time and state:

1. No two open PRs move the same input to the same revision.
2. No PR merges with mismatched releases.
3. At most one open PR has the `release-sync` label.
4. Every open `release-sync` PR moves at least one input to a release
   that differs from `main`'s.

The test runs every cycle on both schedules with both CI durations (12
replays) and asserts the invariants, the blocker (the first controlling
PR's primary: home-manager for 26.05 and 26.11, nixpkgs for 27.05), one
controlling PR per replay, and both inputs on the new release in `main`
before the window ends.

Deliverable: the simulator and the test.

Verification: `bash scripts/tests/release-sync-replay-test.sh`; `nix
build .#checks.x86_64-linux.pre-commit-check`; `shellcheck`.

Prohibitions: do NOT reimplement any part of `decide`, `plan` or `merge`
in the harness; do NOT change `release-sync.sh` or `flake-watch.sh` to
make a replay pass (a failing replay is the gate; see "Execution model");
do NOT start 9.6.

Stop: report the 12 replays' pass/fail and any invariant violation;
await review.

**Done:** all 12 pass with no violation. A watch tick is skipped only when
everything `plan` and `merge` read is unchanged and no dispatch retry
falls due, which keeps the test at about 90 seconds.

### 9.6 -- Replay report and expected output

Scope: `scripts/release-sync-replay.sh` (a `--report` output),
`scripts/tests/release-sync-replay-test.sh`,
`scripts/tests/fixtures/release-sync/replay/expected/` (one report per
replay).

What: per replay, a plain-text report answering:

- **Blocker:** which input crossed first on the branch we track, when,
  and whether the first controlling PR names it as primary and the other
  as `waiting_on`.
- **Detection:** when the controlling PR opened, and the hours from the
  crossing to then.
- **Let through:** how many single-input PRs for the partner opened and
  merged between the controlling PR opening and the partner crossing,
  each with its open and merge time.
- **Pickup:** when the partner joined the controlling PR, and the hours
  from the partner's crossing to then; and any PR the rule closed.
- **Resolution:** when the controlling PR merged; how long each input had
  no update merged.
- **27.05 only:** the actual outcome (#3033 and #3065) beside the
  replayed one.

The test diffs every report against `expected/`. `--update` rewrites
them, for a deliberate, reviewed change only.

Deliverable: the report, the 12 expected files, and a summary table of
the 12 in the PR description.

Verification: the test; the expected files reviewed by the owner.

Prohibitions: do NOT regenerate `expected/` to make the test pass without
the owner's review; do NOT start 9.7.

Stop: report the summary table. This is the gate: await the owner's
sign-off on the outcomes before 9.7.

**Done:** signed off by the owner, 2026-11-30. In every replay the blocker
was identified (home-manager in 26.05 and 26.11, nixpkgs in 27.05), one
controlling PR carried the pair, at most one partner PR went through
during the wait, and the pair merged 0.6-2.5 hours after the second
crossing on the ideal schedule and 1.6-9.9 hours on the observed one.
The observed delay is the watch's: GitHub runs its hourly schedule about
every 8 hours. PR review then corrected the replay twice, both recorded in
the expected reports: CI time is measured from a PR's last push to its
merge (p90 113 to 98 minutes), and the 27.05 observed schedule no longer
invented a watch run before `data_until`, which had let one home-manager
PR through that the real schedule would not have.

### 9.7 -- `update-flakes.yaml`: route the pair

Scope: `.github/workflows/update-flakes.yaml`.

What:

- `get-flake-inputs`: each matrix entry gains `sync_group` (the
  `release_sync` group naming it, else empty), from the policy file.
- `update-flake`: `concurrency: { group: "update-flake-${{
  matrix.sync_group || matrix.name }}", cancel-in-progress: false }`.
- For an entry with a `sync_group`, before the action: build the upstream
  lock in a scratch copy (`nix flake update` of the group's inputs), run
  `release-sync.sh releases` and `decide`, write the decision to the step
  summary, and pass the action `dependency: primary`, `extra-dependencies`,
  `pull-request-title`, `commit-message` and, when `label` is `add`,
  `pull-request-labels: release-sync`.
- After the action, only if it pushed or found the branch current: close
  each PR in `close` with a comment linking the controlling PR, and remove
  the label when `label` is `remove`, both with the PAT.
- An entry without a `sync_group` is passed exactly what it is today.
- The order of operations (push, then label, then close) is the order the
  9.5 replay applies them in. A difference between the two is a bug in
  one of them, and the replay is only evidence for this workflow while
  they agree.

Deliverable: the workflow change.

Verification: `actionlint` and the pre-commit check; a
`workflow_dispatch` with `single_input: home-manager` and one with
`single_input: niri` on the branch (both normal this week) produce the
same PRs as `main`'s workflow would, and the home-manager run's summary
shows `mode: normal`.

Prohibitions: do NOT touch `flake-input-watch.yaml` or
`scripts/flake-watch.sh`; do NOT start 9.8.

Stop: report the two dispatch runs; await review.

**Done:** two changes the verification needed. The workflow checks out
`main`, so a branch dispatch would have run `main`'s policy and no
`release-sync.sh`: the policy and the script now come from the workflow's
own commit (`github.sha`, read with `git show` into `RUNNER_TEMP`, since
`create-pull-request` commits anything in the workspace), while the lock
stays `main`'s; on `main` these are one commit. And a `dry_run` dispatch
input prints each decision to the run summary and skips the action and the
label step. Dry runs from the branch for `home-manager`, `nixpkgs` (both
`normal`, both on 27.05) and `niri` (no sync group; the release-sync steps
skipped) passed without touching a PR.

### 9.8 -- Documentation

Scope: `agents.md` ("Update workflows"), this plan's status.

What: one bullet under "Update workflows": nixpkgs and home-manager are a
release-sync pair; a release mismatch makes the first PR the controlling
PR (`release-sync` label), which picks up the partner once it matches;
the pair is declared in `.github/flake-input-policy.json`.

Deliverable: the bullet; status `pending merge`.

Verification: the pre-commit check (markdownlint).

Prohibitions: do NOT add a skill or a new document.

Stop: report; await review.

**Done.**

## Decisions at activation

By the owner, 2026-11-30:

- **The alert:** `FlakeInputUpdateStuck` firing on a controlling PR that
  waits more than 3 days is accepted; no exporter change.
- **Titles:** the two formats under "One rule, at update time".
- **Merge order:** ahead of Plans 02, 06, 07 and 08; see "Execution
  model".

## Out of scope

- Teaching `scripts/flake-watch.sh` that one PR can cover another input;
  see "The watch needs no change".
- The stable inputs; Renovate's group and `stable-channel-consistency`
  cover them.
- Disabling `home.enableNixpkgsReleaseCheck`. The waiting phase failing is
  correct.
- Pairs other than nixpkgs and home-manager. The policy shape allows more
  groups; none is needed today.
