#!/usr/bin/env bash
# scripts/release-sync-replay.sh
#
# Plan 09 (agent-docs/plans/PLAN_09_RELEASE_SYNC.md), subtask 9.5: a
# discrete-event replay of one release-sync cycle fixture
# (scripts/tests/fixtures/release-sync/replay/{26.05,26.11,27.05}.json) on one
# watch schedule (ideal or observed, scripts/tests/fixtures/release-sync/
# replay/schedule.json) with one CI duration.
#
# The harness only moves data between the REAL scripts/release-sync.sh
# (`decide`) and the REAL scripts/flake-watch.sh (`plan`, `merge`,
# `mark-dispatched`), and a simulated GitHub (open PRs, their labels and
# moves, a clock-driven CI). It reimplements none of their logic: `releases`
# is read from the fixture's own per-revision `release` fields instead of
# calling `release-sync.sh releases` (which needs `nix`), and everything else
# -- the decision of what is normal/sync, what is dispatched, what is stale
# -- is the real decision code.
#
# Usage:
#   release-sync-replay.sh --cycle FILE --schedule-file FILE
#                           --schedule ideal|observed --ci-minutes N
#                           --policy FILE --events FILE [--report FILE]
#
# --cycle: one of the replay fixtures. --schedule-file: schedule.json
# (watch_runs.offset_seconds and ci_minutes; only offset_seconds is read
# here, --ci-minutes is given explicitly so the caller picks median or p90).
# --policy: the real .github/flake-input-policy.json (used for both
# `release-sync.sh decide` and `flake-watch.sh merge`). --events: where the
# newline-delimited JSON event log is written. --report (optional): where a
# plain-text report (subtask 9.6) is written, derived solely from the events
# log just written and --cycle's fixture (a `jq` program; it reads no other
# state and runs no decision code). See REPORT_JQ below for its sections:
# blocker, controlling PR, what the partner's own PRs did while it waited,
# pickup, resolution, and 27.05's actual outcome for comparison.
#
# State: the clock; `main`'s two locked revisions; the open PRs (number,
# branch, the revisions each moves, labels, title, last-push and CI-done
# times); the flake-watch status file. Upstream heads come from the
# fixture's timelines, never from a clock-independent cache: the input has
# not moved past `data_until`.
#
# Schedule: the weekly run always ticks at Sunday 05:00 UTC. The watch ticks
# hourly at :17 on `ideal`; on `observed` it replays schedule.json's real gaps
# between `flake-input-watch` runs, laid from `window.start` (26.05, 26.11)
# or from the real run times within [window.start, data_until] and then the
# same gaps repeating (27.05, whose window extends past the data fetched).
#
# Events, in time order (ties: CI completions first, then the weekly run,
# then the watch run), are append-only JSON lines in --events: watch_run,
# watch_skipped, weekly_run, update_run, pr_opened, pr_refreshed,
# pr_labelled, pr_unlabelled, pr_closed, update_run_done, ci_finished,
# pr_merged, main_changed, upstream_moved, end. See the plan's 9.5 subtask
# for each kind's fields.
#
# Invariants are checked after every event except the ones inside one
# update-flakes run's apply (push, label, close): those can transiently
# duplicate a move the same run's close step then resolves, so the
# checkpoint for that whole run is its own update_run_done, emitted right
# after close. A violation prints the time and the full state to stderr and
# exits 1:
#   1. No two open PRs move the same input to the same revision.
#   2. No PR merges with mismatched releases (checked at merge time).
#   3. At most one open PR carries the release-sync label.
#   4. Every release-sync PR moves at least one input to a release that
#      differs from main's release of that input.
set -euo pipefail
shopt -s inherit_errexit

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLAKE_WATCH="$ROOT/scripts/flake-watch.sh"
RELEASE_SYNC="$ROOT/scripts/release-sync.sh"

usage() {
  sed -n '/^# Usage:/,/^# differs from/p' "$0" | sed 's/^# \{0,1\}//' >&2
}

die() {
  echo "ERROR: $*" >&2
  exit 2
}

[[ $# -ge 1 ]] || {
  usage
  exit 2
}

declare -A ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cycle | --schedule-file | --schedule | --ci-minutes | --policy | --events | --report)
      [[ $# -ge 2 ]] || die "$1 requires a value"
      ARGS["${1#--}"]="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1"
      ;;
  esac
done

for name in cycle schedule-file schedule ci-minutes policy events; do
  [[ -n "${ARGS[$name]:-}" ]] || die "missing --$name"
done
[[ -r "${ARGS[cycle]}" ]] || die "--cycle: no such file: ${ARGS[cycle]}"
[[ -r "${ARGS[schedule-file]}" ]] || die "--schedule-file: no such file: ${ARGS[schedule-file]}"
[[ -r "${ARGS[policy]}" ]] || die "--policy: no such file: ${ARGS[policy]}"
case "${ARGS[schedule]}" in
  ideal | observed) ;;
  *) die "--schedule must be ideal or observed, got: ${ARGS[schedule]}" ;;
esac
[[ "${ARGS[ci-minutes]}" =~ ^[0-9]+$ ]] || die "--ci-minutes must be a non-negative integer"

CYCLE="$(cd "$(dirname "${ARGS[cycle]}")" && pwd)/$(basename "${ARGS[cycle]}")"
SCHEDULE_FILE="$(cd "$(dirname "${ARGS[schedule-file]}")" && pwd)/$(basename "${ARGS[schedule-file]}")"
POLICY="$(cd "$(dirname "${ARGS[policy]}")" && pwd)/$(basename "${ARGS[policy]}")"
CI_SECONDS=$((ARGS[ci-minutes] * 60))
EVENTS="${ARGS[events]}"
: >"$EVENTS"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
STATE="$WORK/state.json"

# ---------------------------------------------------------------------------
# jq helpers shared by several filters below (the DECIDE_JQ pattern in
# release-sync.sh / flake-watch.sh): prepended as a string to each filter
# that needs them, rather than a jq module, to keep every filter a single
# self-contained `jq` invocation.
# ---------------------------------------------------------------------------

read -r -d '' LIBJQ <<'JQ' || true
def release_of($timelines; $input; $rev):
  ([ $timelines[$input][] | select(.rev == $rev) | .release ]) as $rs
  | if ($rs | length) > 0 then $rs[0]
    else error("release-sync-replay: unknown rev \($rev) for \($input)") end;

def head_at($timelines; $input; $t):
  ($timelines[$input]) as $tl
  | ([ $tl[] | select((.at | fromdateiso8601) <= $t) ]) as $upto
  | if ($upto | length) > 0 then $upto[-1] else $tl[0] end;

def owner_of($i): if $i == "nixpkgs" then "NixOS" else "nix-community" end;
def repo_of($i): if $i == "nixpkgs" then "nixpkgs" else "home-manager" end;
def ref_of($i): if $i == "nixpkgs" then "nixos-unstable" else "master" end;
JQ

# ---------------------------------------------------------------------------
# Static schedule: every weekly and watch tick in the window, as
# {t: <epoch seconds>, type: "weekly"|"watch"}, sorted by time and, on a
# tie, weekly before watch (CI completions, handled dynamically in the main
# loop, always come first).
# ---------------------------------------------------------------------------

read -r -d '' STATIC_TICKS_JQ <<'JQ' || true
def gapsOf($offsets): [ range(0; ($offsets | length) - 1) | $offsets[. + 1] - $offsets[.] ];

def idealTicks($ws; $we):
  ($ws | gmtime) as $g
  | ($ws - ($g[4] * 60 + $g[5])) as $hourStart
  | ($hourStart + 17 * 60) as $firstRaw
  | (if $firstRaw < $ws then $firstRaw + 3600 else $firstRaw end) as $first
  | [ range($first; $we + 1; 3600) ];

# 26.05 / 26.11: the window predates any real watch run, so the real gap
# sequence is laid from window.start, offset by the first real run's
# position within its hour.
def observedAligned($ws; $we; $firstIso; $offsets):
  ($firstIso | fromdateiso8601) as $fe
  | ($fe % 3600) as $off
  | ($ws + $off) as $first
  | (gapsOf($offsets)) as $gaps
  | ($gaps | length) as $n
  | ([ $first ] + [ foreach range(0; 4000) as $i ($first; . + $gaps[$i % $n]; .) ])
  | map(select(. <= $we));

# 27.05: the window is exactly the fetched data's range, so the real run
# times are used verbatim within [$ws, $du], then the gap sequence continues
# cyclically for the rest of the window (which extends past data_until). The
# synthetic continuation must never invent a run at or before $du: that
# interval is already covered by $real.
def observedWithData($ws; $we; $du; $firstIso; $offsets):
  ($firstIso | fromdateiso8601) as $fe
  | ([ $offsets[] | . + $fe ] | map(select(. >= $ws and . <= $du))) as $real
  | (gapsOf($offsets)) as $gaps
  | ($gaps | length) as $n
  | ($real + ([ foreach range(0; 4000) as $i ($real[-1]; . + $gaps[$i % $n]; .) ] | map(select(. > $du and . <= $we))));

def weeklyTicks($ws; $we):
  ($ws | gmtime) as $g
  | ($g[6]) as $wday
  | ($ws - ($g[3] * 3600 + $g[4] * 60 + $g[5])) as $midnight
  | (((7 - $wday) % 7)) as $daysToSun
  | ($midnight + $daysToSun * 86400 + 5 * 3600) as $firstRaw
  | (if $firstRaw < $ws then $firstRaw + 7 * 86400 else $firstRaw end) as $first
  | [ range($first; $we + 1; 7 * 86400) ];

($fixture[0].window.start | fromdateiso8601) as $ws
| ($fixture[0].window.end | fromdateiso8601) as $we
| ($fixture[0].data_until | fromdateiso8601) as $du
| (
    if $mode == "ideal" then idealTicks($ws; $we)
    elif $du == $we then observedAligned($ws; $we; $schedule[0].watch_runs.first; $schedule[0].watch_runs.offset_seconds)
    else observedWithData($ws; $we; $du; $schedule[0].watch_runs.first; $schedule[0].watch_runs.offset_seconds)
    end
  ) as $watch
| (weeklyTicks($ws; $we)) as $weekly
| ([ $watch[] | { t: ., type: "watch", pr: 2 } ] + [ $weekly[] | { t: ., type: "weekly", pr: 1 } ])
| sort_by(.t, .pr)
| map({ t, type })
JQ

jq -n --slurpfile fixture "$CYCLE" --slurpfile schedule "$SCHEDULE_FILE" \
  --arg mode "${ARGS[schedule]}" "$STATIC_TICKS_JQ" >"$WORK/ticks.json"

WINDOW_END="$(jq -r '.window.end | fromdateiso8601' "$CYCLE")"

# ---------------------------------------------------------------------------
# State init
# ---------------------------------------------------------------------------

jq -n --slurpfile fixture "$CYCLE" '
  ($fixture[0].start) as $start
  | ($start | { nixpkgs: .nixpkgs.rev, "home-manager": .["home-manager"].rev }) as $main
  | {
      tick_idx: 0,
      main: $main,
      prs: [],
      next_number: 1000,
      status: {},
      prev_watch: null,
      last_upstream: $main
    }
' >"$STATE"

iso() { # epoch -> ISO 8601 UTC
  jq -nr --argjson t "$1" '$t | todateiso8601'
}

# ---------------------------------------------------------------------------
# Invariants
# ---------------------------------------------------------------------------

read -r -d '' INVARIANTS_JQ <<'JQ' || true
($fixture[0].timelines) as $timelines
| ($state.prs) as $prs
| ([ $prs[] | . as $pr | ($pr.moves // {}) | to_entries[] | { num: $pr.number, input: .key, rev: .value } ]) as $allmoves
| ([ $allmoves | group_by([ .input, .rev ])[] | select(length > 1)
     | "two open PRs move \(.[0].input) to \(.[0].rev): #" + ([ .[].num | tostring ] | join(", #")) ]) as $dupMoves
| ([ $prs[] | select((.labels // []) | index("release-sync") != null) ]) as $labelled
| (if ($labelled | length) > 1 then
     [ "more than one open PR labelled release-sync: #" + ([ $labelled[].number | tostring ] | join(", #")) ]
   else [] end) as $multiLabel
| ([ $labelled[] | . as $pr
     | ([ ($pr.moves // {}) | to_entries[]
          | select(release_of($timelines; .key; .value) != release_of($timelines; .key; $state.main[.key])) ]
        | length > 0) as $ok
     | select($ok | not)
     | "release-sync PR #\($pr.number) moves nothing to a release differing from main's" ]) as $noDiffering
| ($dupMoves + $multiLabel + $noDiffering)
JQ

check_invariants() { # t
  local violations
  violations="$(jq -cn --argjson state "$(cat "$STATE")" --slurpfile fixture "$CYCLE" \
    "$LIBJQ
$INVARIANTS_JQ")"
  if [[ "$violations" != "[]" ]]; then
    echo "release-sync-replay: invariant violation at $(iso "$1")" >&2
    jq -r '.[]' <<<"$violations" >&2
    echo "state:" >&2
    jq . "$STATE" >&2
    exit 1
  fi
}

append_event() { # json-object t
  echo "$1" >>"$EVENTS"
  check_invariants "$2"
}

# upstream_moved and watch_skipped change no PR/main state, so nothing an
# invariant depends on can have changed; skipping the check there is purely
# a performance matter (one less jq invocation per tick), not a correctness
# shortcut.
append_event_unchecked() { # json-object
  echo "$1" >>"$EVENTS"
}

# ---------------------------------------------------------------------------
# upstream_moved: checked at the start of processing every event.
# ---------------------------------------------------------------------------

read -r -d '' UPSTREAM_MOVED_JQ <<'JQ' || true
($fixture[0].timelines) as $timelines
| ["home-manager", "nixpkgs"] as $inputs
| [ $inputs[] | . as $i
    | (head_at($timelines; $i; $t).rev) as $rev
    | select($rev != $state.last_upstream[$i])
    | { input: $i, rev: $rev, release: release_of($timelines; $i; $rev) } ]
JQ

emit_upstream_moved() { # t
  local moved
  moved="$(jq -cn --argjson state "$(cat "$STATE")" --slurpfile fixture "$CYCLE" --argjson t "$1" \
    "$LIBJQ
$UPSTREAM_MOVED_JQ")"
  local n
  n="$(jq 'length' <<<"$moved")"
  [[ "$n" != "0" ]] || return 0
  local i
  for ((i = 0; i < n; i++)); do
    local one tISO ev
    one="$(jq -c ".[$i]" <<<"$moved")"
    tISO="$(iso "$1")"
    ev="$(jq -cn --arg t "$tISO" --argjson one "$one" '{t: $t, kind: "upstream_moved"} + $one')"
    append_event_unchecked "$ev"
  done
  jq --argjson moved "$moved" '
    .last_upstream = (reduce $moved[] as $m (.last_upstream; .[$m.input] = $m.rev))
  ' "$STATE" >"$STATE.tmp"
  mv "$STATE.tmp" "$STATE"
}

# ---------------------------------------------------------------------------
# update-flakes run for trigger T at time t: releases + open-prs built from
# state, `release-sync.sh decide` run for real, then its output applied in
# 9.7's order: push, label, close.
# ---------------------------------------------------------------------------

read -r -d '' RELEASES_BUILD_JQ <<'JQ' || true
($fixture[0].timelines) as $timelines
| {
    main: {
      nixpkgs: release_of($timelines; "nixpkgs"; $state.main.nixpkgs),
      "home-manager": release_of($timelines; "home-manager"; $state.main["home-manager"])
    },
    upstream: {
      nixpkgs: head_at($timelines; "nixpkgs"; $t).release,
      "home-manager": head_at($timelines; "home-manager"; $t).release
    }
  }
JQ

read -r -d '' OPEN_PRS_BUILD_JQ <<'JQ' || true
[ $state.prs[] | {
    number,
    headRefName: .branch,
    labels: [ (.labels // [])[] | { name: . } ],
    isCrossRepository: false
  } ]
JQ

update_flakes_run() { # trigger t
  local trigger="$1" t="$2" tISO
  tISO="$(iso "$t")"

  jq -n --argjson state "$(cat "$STATE")" --slurpfile fixture "$CYCLE" --argjson t "$t" \
    "$LIBJQ
$RELEASES_BUILD_JQ" >"$WORK/uf-releases.json"
  jq -n --argjson state "$(cat "$STATE")" "$OPEN_PRS_BUILD_JQ" >"$WORK/uf-open-prs.json"

  local decide
  decide="$(bash "$RELEASE_SYNC" decide --policy "$POLICY" --group nixpkgs-home-manager \
    --trigger "$trigger" --releases "$WORK/uf-releases.json" --open-prs "$WORK/uf-open-prs.json")"

  append_event_unchecked "$(jq -cn --arg t "$tISO" --arg trigger "$trigger" --argjson decide "$decide" \
    '{t: $t, kind: "update_run", trigger: $trigger, decide: $decide}')"

  local primary extras_json label close_json title
  primary="$(jq -r '.primary' <<<"$decide")"
  extras_json="$(jq -c '.extras' <<<"$decide")"
  label="$(jq -r '.label' <<<"$decide")"
  close_json="$(jq -c '.close' <<<"$decide")"
  title="$(jq -r '.title' <<<"$decide")"

  # a. desired moves: primary + extras at their upstream head, minus anything
  # already equal to main (no change).
  local desired
  desired="$(jq -cn --argjson state "$(cat "$STATE")" --slurpfile fixture "$CYCLE" --argjson t "$t" \
    --arg primary "$primary" --argjson extras "$extras_json" \
    "$LIBJQ"'
    ($fixture[0].timelines) as $timelines
    | ([$primary] + $extras) as $inputs
    | ( [ $inputs[] | . as $i | { key: $i, value: head_at($timelines; $i; $t).rev } ] | from_entries )
    | with_entries(select(.value != $state.main[.key]))
  ')"

  # b/c. push: open or refresh update-<primary>.
  local branch="update-$primary"
  local existing_number
  existing_number="$(jq -r --arg b "$branch" '[.prs[] | select(.branch == $b)][0].number // empty' "$STATE")"

  if [[ "$desired" != "{}" ]]; then
    if [[ -z "$existing_number" ]]; then
      local old8 new8 default_title use_title number
      old8="$(jq -r --arg p "$primary" '.main[$p][0:8]' "$STATE")"
      new8="$(jq -rn --argjson d "$desired" --arg p "$primary" '$d[$p][0:8]')"
      default_title="chore(flake/$primary): $old8 -> $new8"
      use_title="$title"
      [[ "$use_title" != "null" ]] || use_title="$default_title"
      number="$(jq -r '.next_number' "$STATE")"
      jq --arg b "$branch" --argjson moves "$desired" --arg title "$use_title" --argjson t "$t" '
        .next_number += 1
        | .prs += [{
            number: .next_number - 1, branch: $b, moves: $moves, labels: [],
            title: $title, last_push: $t, ci_done: ($t + '"$CI_SECONDS"')
          }]
      ' "$STATE" >"$STATE.tmp"
      mv "$STATE.tmp" "$STATE"
      # Invariants are not checked here: within one update-flakes run, this
      # push (step c) can transiently duplicate a move that step e below
      # closes. The checkpoint is update_run_done, after step e.
      append_event_unchecked "$(jq -cn --arg t "$tISO" --argjson n "$number" --arg b "$branch" \
        --argjson moves "$desired" --arg title "$use_title" \
        '{t: $t, kind: "pr_opened", number: $n, branch: $b, moves: $moves, title: $title}')"
    else
      local current_moves
      current_moves="$(jq -c --argjson n "$existing_number" '.prs[] | select(.number == $n) | .moves' "$STATE")"
      if [[ "$current_moves" != "$desired" ]]; then
        local old8 new8 default_title use_title
        old8="$(jq -r --arg p "$primary" '.main[$p][0:8]' "$STATE")"
        new8="$(jq -rn --argjson d "$desired" --arg p "$primary" '$d[$p][0:8]')"
        default_title="chore(flake/$primary): $old8 -> $new8"
        use_title="$title"
        [[ "$use_title" != "null" ]] || use_title="$default_title"
        jq --argjson n "$existing_number" --argjson moves "$desired" --arg title "$use_title" --argjson t "$t" '
          .prs |= map(if .number == $n then . + {
            moves: $moves, title: $title, last_push: $t, ci_done: ($t + '"$CI_SECONDS"')
          } else . end)
        ' "$STATE" >"$STATE.tmp"
        mv "$STATE.tmp" "$STATE"
        append_event_unchecked "$(jq -cn --arg t "$tISO" --argjson n "$existing_number" --arg b "$branch" \
          --argjson moves "$desired" --arg title "$use_title" \
          '{t: $t, kind: "pr_refreshed", number: $n, branch: $b, moves: $moves, title: $title}')"
      fi
    fi
  fi

  # d. label.
  existing_number="$(jq -r --arg b "$branch" '[.prs[] | select(.branch == $b)][0].number // empty' "$STATE")"
  if [[ -n "$existing_number" ]]; then
    local labelled
    labelled="$(jq -r --argjson n "$existing_number" '.prs[] | select(.number == $n) | (.labels // []) | index("release-sync") != null' "$STATE")"
    if [[ "$label" == "add" && "$labelled" == "false" ]]; then
      jq --argjson n "$existing_number" '.prs |= map(if .number == $n then .labels += ["release-sync"] else . end)' \
        "$STATE" >"$STATE.tmp"
      mv "$STATE.tmp" "$STATE"
      append_event_unchecked "$(jq -cn --arg t "$tISO" --argjson n "$existing_number" '{t: $t, kind: "pr_labelled", number: $n}')"
    elif [[ "$label" == "remove" && "$labelled" == "true" ]]; then
      jq --argjson n "$existing_number" '.prs |= map(if .number == $n then .labels -= ["release-sync"] else . end)' \
        "$STATE" >"$STATE.tmp"
      mv "$STATE.tmp" "$STATE"
      append_event_unchecked "$(jq -cn --arg t "$tISO" --argjson n "$existing_number" '{t: $t, kind: "pr_unlabelled", number: $n}')"
    fi
  fi

  # e. close.
  local n_close i
  n_close="$(jq 'length' <<<"$close_json")"
  for ((i = 0; i < n_close; i++)); do
    local cn still_open
    cn="$(jq -r ".[$i]" <<<"$close_json")"
    still_open="$(jq --argjson n "$cn" 'any(.prs[]; .number == $n)' "$STATE")"
    if [[ "$still_open" == "true" ]]; then
      jq --argjson n "$cn" '.prs |= map(select(.number != $n))' "$STATE" >"$STATE.tmp"
      mv "$STATE.tmp" "$STATE"
      append_event_unchecked "$(jq -cn --arg t "$tISO" --argjson n "$cn" '{t: $t, kind: "pr_closed", number: $n, reason: "rule"}')"
    fi
  done

  # Single checkpoint for this run's apply (steps b-e): invariants are
  # checked here, never between them.
  append_event "$(jq -cn --arg t "$tISO" --arg trigger "$trigger" '{t: $t, kind: "update_run_done", trigger: $trigger}')" "$t"
}

# ---------------------------------------------------------------------------
# Watch tick: skip rule, then the real plan -> classify (faked source) ->
# merge -> update-flakes -> mark-dispatched chain.
# ---------------------------------------------------------------------------

read -r -d '' WATCH_BUILD_JQ <<'JQ' || true
($fixture[0].timelines) as $timelines
| ["home-manager", "nixpkgs"] as $inputs
| ([ $inputs[] | . as $i | head_at($timelines; $i; $t) as $h
     | { input: $i, owner: owner_of($i), repo: repo_of($i), ref: ref_of($i),
         locked_rev: $state.main[$i], upstream_rev: $h.rev } ]) as $heads
| ([ $state.prs[] | (.branch | capture("^update-(?<i>.+)$").i) as $i
     | select($inputs | index($i) != null) | $i ] | sort) as $open_prs
| (reduce $state.prs[] as $pr ({};
     (($pr.branch | capture("^update-(?<i>.+)$").i)) as $i
     | if ($inputs | index($i)) != null then . + { ($i): ($pr.moves[$i] // $state.main[$i]) } else . end)
   | to_entries | sort_by(.key) | from_entries) as $pr_revs
| { heads: $heads, open_prs: $open_prs, pr_revs: $pr_revs }
JQ

read -r -d '' SKIP_CHECK_JQ <<'JQ' || true
($state.prev_watch) as $prev
| (21600) as $retry
| (
    if $prev == null then false
    else
      ($built.heads == $prev.heads)
      and ($built.open_prs == $prev.open_prs)
      and ($built.pr_revs == $prev.pr_revs)
      and ($state.status == $prev.status)
      and (
        [ ($state.status.inputs // {}) | to_entries[] | select(.value.dispatched_at != null)
          | (.value.dispatched_at | fromdateiso8601) + $retry ]
        | all(. <= $prev.tick or . > $t)
      )
    end
  ) as $skip
| $built + { skip: $skip }
JQ

watch_tick() { # t
  local t="$1" tISO
  tISO="$(iso "$t")"
  emit_upstream_moved "$t"

  local built
  built="$(jq -cn --argjson state "$(cat "$STATE")" --slurpfile fixture "$CYCLE" --argjson t "$t" \
    "$LIBJQ
$WATCH_BUILD_JQ")"

  local result
  result="$(jq -cn --argjson state "$(cat "$STATE")" --argjson built "$built" --argjson t "$t" "$SKIP_CHECK_JQ")"
  local skip
  skip="$(jq -r '.skip' <<<"$result")"

  if [[ "$skip" == "true" ]]; then
    append_event_unchecked "$(jq -cn --arg t "$tISO" '{t: $t, kind: "watch_skipped"}')"
    jq --argjson t "$t" '.prev_watch.tick = $t' "$STATE" >"$STATE.tmp"
    mv "$STATE.tmp" "$STATE"
    return 0
  fi

  jq -c '.heads' <<<"$result" >"$WORK/heads.json"
  jq -c '.open_prs' <<<"$result" >"$WORK/open-prs.json"
  jq -c '.pr_revs' <<<"$result" >"$WORK/pr-revs.json"
  jq '.status' "$STATE" >"$WORK/previous.json"

  bash "$FLAKE_WATCH" plan --heads "$WORK/heads.json" --open-prs "$WORK/open-prs.json" \
    --pr-revs "$WORK/pr-revs.json" --previous "$WORK/previous.json" --now "$tISO" >"$WORK/plan.json"

  for os in linux darwin; do
    jq -c '{base: "sim", kinds: ([.classify.'"$os"'[].input] | map({(.): "source"}) | add // {})}' \
      "$WORK/plan.json" >"$WORK/$os.json"
  done

  bash "$FLAKE_WATCH" merge --plan "$WORK/plan.json" --previous "$WORK/previous.json" --policy "$POLICY" \
    --linux "$WORK/linux.json" --darwin "$WORK/darwin.json" --now "$tISO" >"$WORK/merged.json"

  jq '.status' "$WORK/merged.json" >"$WORK/merged-status.json"

  local dispatched n_dispatched
  dispatched="$(jq -c '.dispatch' "$WORK/merged.json")"
  n_dispatched="$(jq 'length' <<<"$dispatched")"
  local i
  for ((i = 0; i < n_dispatched; i++)); do
    local input
    input="$(jq -r ".[$i]" <<<"$dispatched")"
    update_flakes_run "$input" "$t"
  done

  jq -cn --argjson status "$(cat "$WORK/merged-status.json")" --argjson dispatched "$dispatched" '
    [ $dispatched[] | { input: ., rev: $status.inputs[.].upstream_rev } ]
  ' >"$WORK/dispatched-for-mark.json"

  bash "$FLAKE_WATCH" mark-dispatched --status "$WORK/merged-status.json" \
    --inputs "$WORK/dispatched-for-mark.json" --now "$tISO" | jq -S . >"$WORK/newstatus.json"

  jq --slurpfile newstatus "$WORK/newstatus.json" --argjson built "$built" --argjson t "$t" '
    .status = $newstatus[0]
    | .prev_watch = { heads: $built.heads, open_prs: $built.open_prs, pr_revs: $built.pr_revs,
                       status: $newstatus[0], tick: $t }
  ' "$STATE" >"$STATE.tmp"
  mv "$STATE.tmp" "$STATE"

  append_event_unchecked "$(jq -cn --arg t "$tISO" --argjson dispatched "$dispatched" \
    '{t: $t, kind: "watch_run", dispatched: $dispatched}')"
}

weekly_tick() { # t
  local t="$1" tISO
  tISO="$(iso "$t")"
  emit_upstream_moved "$t"
  append_event_unchecked "$(jq -cn --arg t "$tISO" '{t: $t, kind: "weekly_run", triggers: ["home-manager", "nixpkgs"]}')"
  update_flakes_run "home-manager" "$t"
  update_flakes_run "nixpkgs" "$t"
}

# ---------------------------------------------------------------------------
# CI completion: the earliest open PR's ci_done.
# ---------------------------------------------------------------------------

process_ci() { # t (an open PR's ci_done, already known == min)
  local t="$1" tISO
  tISO="$(iso "$t")"
  emit_upstream_moved "$t"

  local pr number moves
  pr="$(jq -c --argjson t "$t" '[.prs[] | select(.ci_done == $t)] | sort_by(.number) | .[0]' "$STATE")"
  number="$(jq -r '.number' <<<"$pr")"
  moves="$(jq -c '.moves' <<<"$pr")"

  local pass new_main
  new_main="$(jq -c --argjson moves "$moves" '.main * $moves' "$STATE")"
  pass="$(jq -rn --argjson state "$(cat "$STATE")" --slurpfile fixture "$CYCLE" --argjson m "$new_main" \
    "$LIBJQ"'
    ($fixture[0].timelines) as $timelines
    | release_of($timelines; "nixpkgs"; $m.nixpkgs) == release_of($timelines; "home-manager"; $m["home-manager"])
  ')"

  append_event "$(jq -cn --arg t "$tISO" --argjson n "$number" --argjson pass "$pass" \
    '{t: $t, kind: "ci_finished", number: $n, pass: $pass}')" "$t"

  if [[ "$pass" == "true" ]]; then
    jq --argjson m "$new_main" --argjson n "$number" '
      .main = $m
      | .prs |= map(select(.number != $n))
    ' "$STATE" >"$STATE.tmp"
    mv "$STATE.tmp" "$STATE"

    append_event "$(jq -cn --arg t "$tISO" --argjson n "$number" --argjson moves "$moves" \
      '{t: $t, kind: "pr_merged", number: $n, moves: $moves}')" "$t"

    local releases
    releases="$(jq -cn --argjson state "$(cat "$STATE")" --slurpfile fixture "$CYCLE" \
      "$LIBJQ"'
      ($fixture[0].timelines) as $timelines
      | { nixpkgs: release_of($timelines; "nixpkgs"; $state.main.nixpkgs),
          "home-manager": release_of($timelines; "home-manager"; $state.main["home-manager"]) }
    ')"
    append_event "$(jq -cn --arg t "$tISO" --argjson main "$new_main" --argjson releases "$releases" \
      '{t: $t, kind: "main_changed", main: $main, releases: $releases}')" "$t"

    # After any merge: every other open PR drops moves whose revision the new
    # main already carries; one left with nothing to move is closed.
    local others n_others
    others="$(jq -c '.prs' "$STATE")"
    n_others="$(jq 'length' <<<"$others")"
    local j
    for ((j = 0; j < n_others; j++)); do
      local opr onum trimmed
      opr="$(jq -c ".[$j]" <<<"$others")"
      onum="$(jq -r '.number' <<<"$opr")"
      trimmed="$(jq -c --argjson main "$new_main" '.moves | with_entries(select(.value != $main[.key]))' <<<"$opr")"
      if [[ "$trimmed" != "$(jq -c '.moves' <<<"$opr")" ]]; then
        jq --argjson n "$onum" --argjson moves "$trimmed" '
          .prs |= map(if .number == $n then . + { moves: $moves } else . end)
        ' "$STATE" >"$STATE.tmp"
        mv "$STATE.tmp" "$STATE"
      fi
      if [[ "$trimmed" == "{}" ]]; then
        jq --argjson n "$onum" '.prs |= map(select(.number != $n))' "$STATE" >"$STATE.tmp"
        mv "$STATE.tmp" "$STATE"
        append_event "$(jq -cn --arg t "$tISO" --argjson n "$onum" '{t: $t, kind: "pr_closed", number: $n, reason: "empty"}')" "$t"
      fi
    done
  else
    jq --argjson n "$number" '.prs |= map(if .number == $n then .ci_done = null else . end)' \
      "$STATE" >"$STATE.tmp"
    mv "$STATE.tmp" "$STATE"
  fi
}

# ---------------------------------------------------------------------------
# Main loop: process events in time order, CI completions before the weekly
# run before the watch run on a tie.
# ---------------------------------------------------------------------------

N_TICKS="$(jq 'length' "$WORK/ticks.json")"

while true; do
  ci_t="$(jq -r --argjson we "$WINDOW_END" '[.prs[] | select(.ci_done != null and .ci_done <= $we) | .ci_done] | min // empty' "$STATE")"

  idx="$(jq -r '.tick_idx' "$STATE")"
  static_t=""
  static_type=""
  if ((idx < N_TICKS)); then
    static_t="$(jq -r --argjson i "$idx" --argjson we "$WINDOW_END" '.[$i] | if .t <= $we then .t else empty end' "$WORK/ticks.json")"
    static_type="$(jq -r --argjson i "$idx" '.[$i].type' "$WORK/ticks.json")"
  fi

  if [[ -n "$ci_t" ]] && { [[ -z "$static_t" ]] || ((ci_t <= static_t)); }; then
    process_ci "$ci_t"
  elif [[ -n "$static_t" ]]; then
    if [[ "$static_type" == "weekly" ]]; then
      weekly_tick "$static_t"
    else
      watch_tick "$static_t"
    fi
    jq '.tick_idx += 1' "$STATE" >"$STATE.tmp"
    mv "$STATE.tmp" "$STATE"
  else
    break
  fi
done

emit_upstream_moved "$WINDOW_END"
releases_end="$(jq -cn --argjson state "$(cat "$STATE")" --slurpfile fixture "$CYCLE" \
  "$LIBJQ"'
  ($fixture[0].timelines) as $timelines
  | { nixpkgs: release_of($timelines; "nixpkgs"; $state.main.nixpkgs),
      "home-manager": release_of($timelines; "home-manager"; $state.main["home-manager"]) }
')"
append_event "$(jq -cn --arg t "$(iso "$WINDOW_END")" --argjson main "$(jq -c '.main' "$STATE")" --argjson releases "$releases_end" \
  '{t: $t, kind: "end", main: $main, releases: $releases}')" "$WINDOW_END"

# ---------------------------------------------------------------------------
# --report (subtask 9.6): a plain-text report derived only from --events
# (just written above, in full) and --cycle's fixture. No simulation state,
# no decision code: everything here is read back out of the event log, the
# same way a human reviewing it would.
# ---------------------------------------------------------------------------

if [[ -n "${ARGS[report]:-}" ]]; then
  read -r -d '' REPORT_JQ <<'JQ' || true
def fmt1($x):
  (if $x < 0 then -1 else 1 end) as $sign
  | ($x * $sign) as $abs
  | (($abs * 10) | round) as $r10
  | ($r10 / 10 | floor) as $ip
  | ($r10 - ($ip * 10)) as $dp
  | (if $sign < 0 then "-" else "" end) + ($ip | tostring) + "." + ($dp | tostring);

def fmtsigned($x): (if $x < 0 then fmt1($x) else "+" + fmt1($x) end);

def hrs($a; $b): ($b - $a) / 3600;

def epoch($t): $t | fromdateiso8601;

# the longest stretch, within [$s, $e], during which no PR merge moved
# $input: the window's own bounds act as fenceposts either side of whatever
# merges actually happened, so an input with no in-window merge at all shows
# the whole window as its gap.
def gapFor($evs; $input; $s; $e):
  ([ $evs[] | select(.kind == "pr_merged" and ((.moves // {}) | has($input))) | epoch(.t)
     | select(. >= $s and . <= $e) ]) as $ts
  | (([$s] + $ts + [$e]) | sort) as $all
  | ([ range(0; ($all | length) - 1) | ($all[. + 1] - $all[.]) ] | max);

# invariant 1, replayed from the event log's own record of which PRs were
# open and what they moved, instead of trusting that the simulator (which
# already checks it live) never wrote a violating log. Open-PR state is
# still updated on every pr_opened/pr_refreshed/pr_closed/pr_merged event,
# but duplicates are only evaluated at event boundaries other than inside an
# update run: the state between an update_run event and its update_run_done
# can transiently hold a duplicate (a push, step c, before the close that
# resolves it, step e), the same way the simulator's own live check skips
# it.
def checkDup($state):
  ([ $state | to_entries[] | . as $pr | ($pr.value // {}) | to_entries[]
     | { num: $pr.key, input: .key, rev: .value } ]) as $allmoves
  | [ $allmoves | group_by([.input, .rev])[] | select(length > 1)
      | "two open PRs move \(.[0].input) to \(.[0].rev): #" + ([ .[].num ] | join(", #")) ];

def dupCheck($evs):
  reduce $evs[] as $e ({state: {}, inRun: false, violations: []};
    if $e.kind == "update_run" then .inRun = true
    elif $e.kind == "update_run_done" then
      (.inRun = false) as $u
      | $u + { violations: ($u.violations + checkDup($u.state)) }
    elif (["pr_opened", "pr_refreshed", "pr_closed", "pr_merged"] | index($e.kind)) then
      (
        (if $e.kind == "pr_opened" or $e.kind == "pr_refreshed"
         then .state + { ($e.number | tostring): $e.moves }
         else .state | del(.[$e.number | tostring]) end) as $ns
        | (. + { state: $ns }) as $u
        | if $u.inRun then $u else $u + { violations: ($u.violations + checkDup($ns)) } end
      )
    else . end
  ) | .violations | unique;

($fixture[0]) as $cycle
| ($events) as $evs
| ($cycle.release) as $release
| (epoch($cycle.crossings["home-manager"])) as $hmCross
| (epoch($cycle.crossings.nixpkgs)) as $nxCross
| (if $hmCross < $nxCross then "home-manager" else "nixpkgs" end) as $blocker
| (if $blocker == "home-manager" then "nixpkgs" else "home-manager" end) as $otherOfBlocker
| (if $hmCross < $nxCross then $hmCross else $nxCross end) as $firstCrossEpoch
| (if $hmCross < $nxCross then $nxCross else $hmCross end) as $secondCrossEpoch

| ([ $evs[] | select(.kind == "pr_labelled") ] | sort_by(.t)) as $labelled
| ($labelled[0].number) as $ctrl
| ($labelled[0].t) as $firstLabelAt

| ([ $evs[] | select(.kind == "pr_opened" and .number == $ctrl) ] | sort_by(.t) | .[0]) as $ctrlOpenedEv
| ($ctrlOpenedEv.t) as $ctrlOpenedAt
| ($ctrlOpenedEv.branch | ltrimstr("update-")) as $primary
| (if $primary == "nixpkgs" then "home-manager" else "nixpkgs" end) as $partner
| (if $primary == $blocker then "yes" else "no" end) as $primaryMatches

| ([ $evs[] | select(.kind == "update_run" and .decide.label == "add") ] | sort_by(.t) | .[0].decide.waiting_on) as $waitingOnAtLabel

| (fmt1(hrs(epoch($cycle.crossings[$blocker]); epoch($firstLabelAt)))) as $detectionHours

| ([ $evs[] | select(.kind == "pr_merged" and .number == $ctrl) ] | sort_by(.t) | .[0].t) as $ctrlMergedAt

| ($cycle.crossings[$partner]) as $partnerCross
| ([ $evs[] | select(.kind == "pr_opened" and .branch == ("update-" + $partner)) ] | sort_by(.t)) as $partnerOpens
| ([ $partnerOpens[] | select(
      epoch(.t) >= epoch($ctrlOpenedAt)
      and epoch(.t) < epoch($ctrlMergedAt)
      and epoch(.t) < epoch($partnerCross)
    ) ]) as $letThrough
| ([ $letThrough[] | . as $o
     | ($o.number) as $n
     | ([ $evs[] | select(.kind == "pr_merged" and .number == $n) ] | sort_by(.t) | .[0].t) as $m
     | { number: $n, opened: $o.t, merged: $m } ]) as $letThroughDetail
| ([ $letThroughDetail[] | select(.merged != null) ] | length) as $letThroughMergedCount

| ([ $evs[] | select(.number == $ctrl and (.kind == "pr_opened" or .kind == "pr_refreshed")
     and ((.moves // {}) | has($partner))) ] | sort_by(.t) | .[0].t) as $partnerJoinedAt
| (fmt1(hrs(epoch($partnerCross); epoch($partnerJoinedAt)))) as $pickupHours
| ([ $evs[] | select(.kind == "pr_closed" and .reason == "rule") | .number ] | unique) as $closedByRule

| (fmt1(hrs($secondCrossEpoch; epoch($ctrlMergedAt)))) as $resolutionHours

| ([ $evs[] | select(.kind == "ci_finished" and .number == $ctrl) ]) as $ciEvents
| ($ciEvents | length) as $ciCount
| ([ $ciEvents[] | select(.pass == true) ] | length) as $ciPass
| ([ $ciEvents[] | select(.pass == false) ] | length) as $ciFail

| (fmt1(gapFor($evs; "home-manager"; $firstCrossEpoch; epoch($ctrlMergedAt)) / 3600)) as $gapHM
| (fmt1(gapFor($evs; "nixpkgs"; $firstCrossEpoch; epoch($ctrlMergedAt)) / 3600)) as $gapNX

| (dupCheck($evs)) as $dup
| ([ $evs[] | select(.kind == "end") ] | .[0].releases) as $endReleases

| (
    [ "home-manager", "nixpkgs" ]
    | map(
        "  \(.): \($cycle.crossings[.])"
        + (if . == $blocker then "          (earlier first)" else "" end)
      )
  ) as $crossingLines

| (
    if ($letThroughDetail | length) == 0 then [ "  none" ]
    else [ $letThroughDetail[] | "  #\(.number) opened \(.opened) merged \(.merged // "not merged")" ]
    end
  ) as $letThroughLines

| (
    if ($closedByRule | length) == 0 then "none"
    else ($closedByRule | map("#" + (tostring)) | join(", "))
    end
  ) as $closedByRuleStr

| (if ($dup | length) == 0 then "none" else ($dup | join("; ")) end) as $dupStr

| (
    [
      "replay: \($release) schedule=\($schedule) ci=\($ci)min",
      "window: \($cycle.window.start) .. \($cycle.window.end) (history until \($cycle.data_until))",
      "",
      "crossings (first on the branch we track):"
    ]
    + $crossingLines
    + [
      "blocker: \($blocker) crossed first; partner \($otherOfBlocker)",
      "",
      "controlling PR: #\($ctrl) update-\($primary) (opened as a PR at \($ctrlOpenedAt), became controlling at \($firstLabelAt))",
      "  primary matches blocker: \($primaryMatches)",
      "  waiting_on at first label: \($waitingOnAtLabel // "none")",
      "  detection: \($detectionHours)h",
      "",
      "let through (partner single-input PRs opened while the controlling PR was open and before the partner crossed):",
      "  \($letThroughDetail | length) opened, \($letThroughMergedCount) merged"
    ]
    + $letThroughLines
    + [
      "",
      "pickup:",
      "  partner joined the controlling PR at \($partnerJoinedAt)",
      "  hours after the partner's crossing: \($pickupHours)h",
      "  PRs closed by the rule: \($closedByRuleStr)",
      "",
      "resolution:",
      "  controlling PR merged at \($ctrlMergedAt)",
      "  hours from the second crossing to merge: \($resolutionHours)h",
      "  CI runs of the controlling PR: \($ciCount) (\($ciPass) pass, \($ciFail) fail)",
      "  hours each input had no update merged: home-manager \($gapHM)h, nixpkgs \($gapNX)h",
      "",
      "duplicates: \($dupStr)",
      "end: nixpkgs \($endReleases.nixpkgs), home-manager \($endReleases["home-manager"])"
    ]
    + (
        if $cycle.actual != null then
          [ "", "actual (this repo, \($release)):" ]
          + [ $cycle.actual.prs[] | "  #\(.number) \(.input) opened \(.created), merged \(.merged)" ]
          + [
              "  replay merged the pair "
              + fmtsigned(
                  hrs(
                    ([ $cycle.actual.prs[] | epoch(.merged) ] | max);
                    epoch($ctrlMergedAt)
                  )
                )
              + "h relative to the actual merge"
            ]
        else []
        end
      )
  ) as $lines
| ($lines | join("\n"))
JQ

  jq -rn --slurpfile fixture "$CYCLE" --slurpfile events "$EVENTS" \
    --arg schedule "${ARGS[schedule]}" --arg ci "${ARGS[ci-minutes]}" \
    "$REPORT_JQ" >"${ARGS[report]}"
fi
