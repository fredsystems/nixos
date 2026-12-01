#!/usr/bin/env bash
#
# release-sync-replay-test.sh -- runs scripts/release-sync-replay.sh over
# every cycle fixture (scripts/tests/fixtures/release-sync/replay/
# {26.05,26.11,27.05}.json) on both schedules (ideal, observed) with both
# measured CI durations (schedule.json's ci_minutes.median and .p90): 12
# replays. Asserts, per replay, that the simulator's own invariants held and
# the outcome matches Plan 09's design (agent-docs/plans/
# PLAN_09_RELEASE_SYNC.md, "Decisions"): the right input blocks first, one
# controlling PR, both inputs land on the new release, and no PR the rule
# ever labelled is later closed as merely "empty" (that reason is for a
# partner's own PR the controlling PR's merge made redundant, never for the
# controlling PR itself).
#
# Runs as a flake check (`.#checks.<system>.release-sync-replay`) and a
# pre-commit hook. No network: everything is read from the committed
# fixtures and the real .github/flake-input-policy.json.
#
# Also writes each replay's --report (subtask 9.6) and diffs it against
# scripts/tests/fixtures/release-sync/replay/expected/<cycle>-<schedule>-
# ci<minutes>.txt; a diff is a FAIL, printing the diff. `--update`, as the
# first argument, rewrites the expected files from the current reports
# instead of diffing them -- for a deliberate, reviewed change only.
#
# Usage: bash scripts/tests/release-sync-replay-test.sh [--update]
#                                                        (from the repo root)

set -euo pipefail

UPDATE=false
if [[ "${1:-}" == "--update" ]]; then
  UPDATE=true
  shift
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
REPLAY="$ROOT/scripts/release-sync-replay.sh"
FIXTURES="$ROOT/scripts/tests/fixtures/release-sync/replay"
SCHEDULE="$FIXTURES/schedule.json"
POLICY="$ROOT/.github/flake-input-policy.json"
EXPECTED="$FIXTURES/expected"

START_S=$SECONDS

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); }
bad() {
  FAIL=$((FAIL + 1))
  printf 'FAIL: %s\n' "$1" >&2
  [[ $# -lt 2 ]] || printf '      %s\n' "${@:2}" >&2
}
eq() { # name expected actual
  if [[ "$2" == "$3" ]]; then ok; else bad "$1" "expected: $2" "actual:   $3"; fi
}

MEDIAN_CI="$(jq -r '.ci_minutes.median' "$SCHEDULE")"
P90_CI="$(jq -r '.ci_minutes.p90' "$SCHEDULE")"

# Each cycle's blocker (the input whose own release moves first on the
# branch we track; see the plan's "Background" table).
declare -A BLOCKER=(
  ["26.05"]="home-manager"
  ["26.11"]="home-manager"
  ["27.05"]="nixpkgs"
)

read -r -d '' STATS_JQ <<'JQ' || true
. as $events
| ([ $events[] | select(.kind == "pr_labelled") ]) as $labelled
| ($labelled | map(.number) | unique) as $labelledNumbers
| ($labelledNumbers[0] // null) as $ctrl
| (if $ctrl == null then null
   else ([ $events[] | select(.kind == "pr_opened" and .number == $ctrl) ] | .[0])
   end) as $openedEv
| ($openedEv.branch // null) as $branch
| (if $branch == null then null else ($branch | ltrimstr("update-")) end) as $primary
| (if $primary == null then null elif $primary == "nixpkgs" then "home-manager" else "nixpkgs" end) as $partner
| ($openedEv.t // null) as $openedAt
| (if $ctrl == null then null
   else ([ $events[] | select(.kind == "pr_merged" and .number == $ctrl) ] | .[0].t // null)
   end) as $mergedAt
| (if $ctrl == null then null
   else ([ $events[] | select(.number == $ctrl and (.kind == "pr_opened" or .kind == "pr_refreshed"))
           | select((.moves | keys | length) == 2) ] | .[0].t // null)
   end) as $partnerJoinedAt
| (if $ctrl == null or $mergedAt == null then []
   else [ $events[] | select(.kind == "pr_merged" and .number != $ctrl
           and (.moves | keys) == [$partner] and .t >= $openedAt and .t < $mergedAt) ]
   end) as $partnerSingle
| ([ $events[] | select(.kind == "end") ] | .[0]) as $end
| ([ $events[] | select(.kind == "pr_closed" and .reason == "empty"
     and (.number as $n | $labelledNumbers | index($n) != null)) ]) as $closedEmptyLabelled
| {
    ctrl: $ctrl, branch: $branch, primary: $primary, partner: $partner,
    openedAt: $openedAt, mergedAt: $mergedAt, partnerJoinedAt: $partnerJoinedAt,
    partnerSingleCount: ($partnerSingle | length),
    labelledNumbers: $labelledNumbers,
    endReleases: $end.releases,
    closedEmptyLabelledCount: ($closedEmptyLabelled | length)
  }
JQ

for cycle in 26.05 26.11 27.05; do
  for schedule in ideal observed; do
    for label in median:"$MEDIAN_CI" p90:"$P90_CI"; do
      ciname="${label%%:*}"
      ci="${label##*:}"
      name="$cycle $schedule ci=$ci ($ciname)"
      events="$T/$cycle-$schedule-$ciname.jsonl"
      report="$T/$cycle-$schedule-ci$ci.txt"
      expected="$EXPECTED/$cycle-$schedule-ci$ci.txt"

      set +e
      OUT="$(bash "$REPLAY" --cycle "$FIXTURES/$cycle.json" --schedule-file "$SCHEDULE" \
        --schedule "$schedule" --ci-minutes "$ci" --policy "$POLICY" --events "$events" \
        --report "$report" 2>&1)"
      RC=$?
      set -e
      eq "$name: simulator exits 0 (invariants held)" 0 "$RC"
      if [[ $RC -ne 0 ]]; then
        printf '%s\n' "$OUT" >&2
        continue
      fi

      if $UPDATE; then
        mkdir -p "$EXPECTED"
        cp "$report" "$expected"
        printf 'updated: %s\n' "$expected"
      elif diff -u "$expected" "$report" >"$T/diff.txt" 2>&1; then
        ok
      else
        FAIL=$((FAIL + 1))
        printf 'FAIL: %s: report matches expected/%s\n' "$name" "$(basename "$expected")" >&2
        sed 's/^/      /' "$T/diff.txt" >&2
      fi

      stats="$(jq -cs "$STATS_JQ" "$events")"
      release="$(jq -r '.release' "$FIXTURES/$cycle.json")"

      eq "$name: blocker is ${BLOCKER[$cycle]} (the controlling PR's primary)" \
        "${BLOCKER[$cycle]}" "$(jq -r '.primary // "none"' <<<"$stats")"
      eq "$name: exactly one PR is ever labelled release-sync" \
        "1" "$(jq -r '.labelledNumbers | length' <<<"$stats")"
      eq "$name: end shows both inputs on $release" \
        "$(jq -cnS --arg r "$release" '{nixpkgs: $r, "home-manager": $r}')" \
        "$(jq -cS '.endReleases' <<<"$stats")"
      eq "$name: no labelled PR is ever closed as merely empty" \
        "0" "$(jq -r '.closedEmptyLabelledCount' <<<"$stats")"

      printf '%s: controlling PR opened %s, partner joined %s, merged %s, partner-only merges while open: %s\n' \
        "$name" \
        "$(jq -r '.openedAt // "?"' <<<"$stats")" \
        "$(jq -r '.partnerJoinedAt // "?"' <<<"$stats")" \
        "$(jq -r '.mergedAt // "?"' <<<"$stats")" \
        "$(jq -r '.partnerSingleCount' <<<"$stats")"
    done
  done
done

ELAPSED=$((SECONDS - START_S))
printf 'elapsed: %ds\n' "$ELAPSED"
printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
