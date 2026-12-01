#!/usr/bin/env bash
# scripts/release-sync-replay-fetch.sh
#
# Fetches real upstream history for Plan 09's replay (9.4-9.6) and writes it
# as committed fixtures. See agent-docs/plans/PLAN_09_RELEASE_SYNC.md
# ("Background", "Proven against the last three cycles before it ships",
# subtask 9.4).
#
# For each of the three release cycles (26.05, 26.11, 27.05) this finds when
# home-manager's master prepared the release and when nixos-unstable first
# carried nixpkgs' bump of it (via prometheus.nixos.org), builds the window
# those replay against (7 days either side of the two crossings), and
# records each input's revision timeline across that window. It also
# records the real start times of every scheduled flake-input-watch run and
# the observed update-PR CI duration, for the replay's "observed" schedule
# and CI-duration modes. History is only ever fetched up to DATA_UNTIL
# (below), so a later re-fetch does not pick up revisions, commits or
# scheduled runs that did not exist yet at the original fetch.
#
# This needs the network (GitHub's API via `gh`, and prometheus.nixos.org
# via `curl`) and is run BY HAND, never in CI -- there is no hook or check
# that invokes it. The fixtures it writes
# (scripts/tests/fixtures/release-sync/replay/*.json) are committed and
# consumed read-only by 9.5's replay and its test; never hand-edit them,
# re-run this script instead.
#
# Usage:
#   scripts/release-sync-replay-fetch.sh [OUT_DIR]
#
# OUT_DIR defaults to scripts/tests/fixtures/release-sync/replay (relative
# to the current directory). Writes 26.05.json, 26.11.json, 27.05.json and
# schedule.json there, each `jq -S`'d (sorted keys) with a trailing
# newline, so a re-fetch diffs cleanly against what is committed.
#
# Requires: gh (authenticated), curl, jq, GNU date.
#
# shellcheck disable=SC2016 # file-wide: single-quoted jq programs below use
# $name for jq variables (bound via --arg/--argjson), never shell
# interpolation.
set -euo pipefail
shopt -s inherit_errexit

OUT_DIR="${1:-scripts/tests/fixtures/release-sync/replay}"

NIXPKGS_REPO="NixOS/nixpkgs"
HM_REPO="nix-community/home-manager"
WATCH_REPO="fredsystems/nixos"
PROM_URL="https://prometheus.nixos.org/api/v1/query_range"

# release previous_release nixpkgs-bump-short home-manager-prepare-short
CYCLES=(
  "26.05 25.11 2493002b 84335911"
  "26.11 26.05 a2e55e31 94875306"
  "27.05 26.11 d5c5e2c7 8773bc13"
)

MAX_HM_COMMITS=400

# History after this instant is not fetched, so the fixtures are
# reproducible; the replay treats each upstream as unmoved after
# `data_until`.
DATA_UNTIL="2026-11-30T21:00:00Z"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

# jq function library, prepended to every jq program below.
JQLIB='
  def iso2epoch: strptime("%Y-%m-%dT%H:%M:%SZ") | mktime;
  def epoch2iso: gmtime | strftime("%Y-%m-%dT%H:%M:%SZ");
  def floor_hour: . - (. % 3600);
'

# -r is safe for object/array results too: it only affects a bare top-level
# string result, which is exactly the case (a raw ISO date) where callers
# need the quotes stripped.
jqp() {
  jq -r "$JQLIB"$'\n'"$1" "${@:2}"
}

jqpn() {
  jq -nr "$JQLIB"$'\n'"$1" "${@:2}"
}

resolve_sha() {
  gh api "repos/$1/commits/$2" --jq .sha
}

commit_date() {
  gh api "repos/$1/commits/$2" --jq .commit.committer.date
}

declare -A COMPARE_CACHE=()

compare_status() {
  local repo="$1" base="$2" rev="$3" key status
  key="$repo|$base|$rev"
  if [[ -z "${COMPARE_CACHE[$key]+x}" ]]; then
    status=$(gh api "repos/$repo/compare/$base...$rev" --jq .status)
    case "$status" in
      ahead | behind | identical | diverged) ;;
      *) die "repos/$repo/compare/$base...$rev: unexpected status: $status" ;;
    esac
    COMPARE_CACHE[$key]="$status"
  fi
  echo "${COMPARE_CACHE[$key]}"
}

# compare_map REPO BASE REV... -> {"<rev>": "<status>", ...}
compare_map() {
  local repo="$1" base="$2" rev status
  shift 2
  for rev in "$@"; do
    status=$(compare_status "$repo" "$base" "$rev")
    printf '%s %s\n' "$rev" "$status"
  done | jq -R -n '[inputs | split(" ") | {(.[0]): .[1]}] | add // {}'
}

prometheus_query() {
  local start="$1" end="$2" raw status
  raw=$(curl -sf "$PROM_URL" \
    --data-urlencode 'query=channel_revision{channel="nixos-unstable"}' \
    --data-urlencode "start=$start" \
    --data-urlencode "end=$end" \
    --data-urlencode 'step=3600') || die "prometheus query [$start,$end] failed"
  status=$(echo "$raw" | jq -r .status)
  [[ "$status" == "success" ]] || die "prometheus query [$start,$end] returned status=$status"
  echo "$raw"
}

# revision_timeline CANDIDATES_JSON REPO BASE_SHA NEW_RELEASE PREVIOUS_RELEASE
# -> sorted [{at, rev, release}], trimmed to window_start/window_end.
revision_timeline() {
  local candidates="$1" repo="$2" base="$3" new="$4" previous="$5" ws="$6" we="$7"
  local revs map
  revs=$(echo "$candidates" | jq -r '.[].revision // .[].rev')
  # shellcheck disable=SC2086 # word-splitting of $revs (one sha per line) is intended
  map=$(compare_map "$repo" "$base" $revs)
  jqpn '
    def rel($rev):
      ($statuses[$rev] // error("no compare status for \($rev)")) as $s
      | if ($s == "ahead" or $s == "identical") then $new else $previous end;
    ($candidates
      | map({
          at: (.at // (.first_seen_epoch | epoch2iso)),
          rev: (.rev // .revision),
          release: rel(.rev // .revision)
        })
      | sort_by(.at)
    ) as $all
    | ($ws | iso2epoch) as $ws_epoch
    | ($we | iso2epoch) as $we_epoch
    | ($all | map(select((.at | iso2epoch) <= $we_epoch))) as $kept
    | ($kept | map(select((.at | iso2epoch) < $ws_epoch))) as $before
    | ($kept | map(select((.at | iso2epoch) >= $ws_epoch))) as $within
    | ((if ($before | length) > 0 then [($before | sort_by(.at) | .[-1])] else [] end) + $within)
    | sort_by(.at, .rev)
  ' --argjson candidates "$candidates" --argjson statuses "$map" \
    --arg new "$new" --arg previous "$previous" --arg ws "$ws" --arg we "$we"
}

timeline_start() {
  local timeline="$1" ws="$2"
  jqpn '
    ($ws | iso2epoch) as $ws_epoch
    | ($timeline | map(select((.at | iso2epoch) <= $ws_epoch)) | sort_by(.at) | .[-1])
    | if . == null then error("timeline has no entry at or before window start") else . end
  ' --argjson timeline "$timeline" --arg ws "$ws"
}

assert_timeline() {
  local timeline="$1" new="$2" previous="$3" label="$4" start_release="$5" diagnosis
  [[ "$start_release" == "$previous" ]] ||
    die "$label: start release is $start_release, expected $previous"
  diagnosis=$(jqpn '
    (reduce $timeline[] as $e ({seen_new: false, bad: false};
        if $e.release == $new then {seen_new: true, bad: .bad}
        else {seen_new: .seen_new, bad: (.bad or .seen_new)}
        end
      )) as $r
    | if $r.bad then "regresses from \($new) back to an earlier release"
      elif ($r.seen_new | not) then "never reaches \($new)"
      else "ok" end
  ' --argjson timeline "$timeline" --arg new "$new" --arg previous "$previous")
  [[ "$diagnosis" == "ok" ]] || die "$label: $diagnosis"
}

fetch_cycle() {
  local release="$1" previous="$2" nixpkgs_short="$3" hm_short="$4"
  echo "== cycle $release (previous $previous) ==" >&2

  local nixpkgs_bump_sha hm_bump_sha nixpkgs_bump_date hm_crossing_iso
  nixpkgs_bump_sha=$(resolve_sha "$NIXPKGS_REPO" "$nixpkgs_short")
  hm_bump_sha=$(resolve_sha "$HM_REPO" "$hm_short")
  nixpkgs_bump_date=$(commit_date "$NIXPKGS_REPO" "$nixpkgs_bump_sha")
  hm_crossing_iso=$(commit_date "$HM_REPO" "$hm_bump_sha")

  # --- nixpkgs crossing: first nixos-unstable revision ahead of/at the bump ---
  # The query's start parameter is the grid's phase, so it is floored to the
  # hour first: an unaligned start (the bump commit's exact second) would
  # report each revision's first_seen on an odd-minute grid instead of the
  # hour prometheus actually samples channel_revision on.
  local crossing_start crossing_end crossing_raw crossing_candidates crossing_result
  local nixpkgs_crossing_iso
  crossing_start=$(jqpn '$d | iso2epoch | floor_hour | (. - 86400) | epoch2iso' --arg d "$nixpkgs_bump_date")
  crossing_end=$(jqpn '$d | iso2epoch | floor_hour | (. + 20*86400) | epoch2iso' --arg d "$nixpkgs_bump_date")
  crossing_raw=$(prometheus_query "$crossing_start" "$crossing_end")
  crossing_candidates=$(echo "$crossing_raw" | jq -c '.data.result // [] | map({revision: .metric.revision, first_seen_epoch: (.values[0][0])})')
  [[ "$(echo "$crossing_candidates" | jq 'length')" -gt 0 ]] ||
    die "$release: no nixos-unstable revisions found in crossing window"

  local crossing_revs crossing_map
  crossing_revs=$(echo "$crossing_candidates" | jq -r '.[].revision')
  # shellcheck disable=SC2086
  crossing_map=$(compare_map "$NIXPKGS_REPO" "$nixpkgs_bump_sha" $crossing_revs)
  crossing_result=$(jqpn '
    ($candidates
      | map(select(($statuses[.revision] // error("no compare status")) as $s | $s == "ahead" or $s == "identical"))
      | sort_by(.first_seen_epoch)
      | .[0]
    ) as $hit
    | if $hit == null then error("no crossing revision found for nixpkgs")
      else {rev: $hit.revision, at: ($hit.first_seen_epoch | epoch2iso)} end
  ' --argjson candidates "$crossing_candidates" --argjson statuses "$crossing_map")
  nixpkgs_crossing_iso=$(echo "$crossing_result" | jq -r .at)

  echo "  home-manager crossing: $hm_crossing_iso" >&2
  echo "  nixpkgs crossing:      $nixpkgs_crossing_iso" >&2

  # --- window ---
  local window window_start window_end
  window=$(jqpn '
    ($a | iso2epoch) as $ea | ($b | iso2epoch) as $eb
    | ([$ea, $eb] | min) as $earlier | ([$ea, $eb] | max) as $later
    | {
        start: (($earlier - 7 * 86400) | floor_hour | epoch2iso),
        end: (($later + 7 * 86400) | floor_hour | epoch2iso)
      }
  ' --arg a "$nixpkgs_crossing_iso" --arg b "$hm_crossing_iso")
  window_start=$(echo "$window" | jq -r .start)
  window_end=$(echo "$window" | jq -r .end)
  echo "  window: $window_start .. $window_end" >&2

  # History is fetched only up to DATA_UNTIL, so a later re-fetch does not
  # pick up revisions/commits that did not exist yet at the first fetch.
  local data_until
  data_until=$(jqpn '[$we, $cutoff] | map(iso2epoch) | min | epoch2iso' --arg we "$window_end" --arg cutoff "$DATA_UNTIL")
  echo "  data_until: $data_until" >&2

  # --- nixpkgs timeline ---
  local nixpkgs_query_start nixpkgs_raw nixpkgs_candidates nixpkgs_timeline nixpkgs_start
  nixpkgs_query_start=$(jqpn '$s | iso2epoch | (. - 2*86400) | epoch2iso' --arg s "$window_start")
  nixpkgs_raw=$(prometheus_query "$nixpkgs_query_start" "$data_until")
  nixpkgs_candidates=$(echo "$nixpkgs_raw" | jq -c '.data.result // [] | map({revision: .metric.revision, first_seen_epoch: (.values[0][0])})')
  nixpkgs_timeline=$(revision_timeline "$nixpkgs_candidates" "$NIXPKGS_REPO" "$nixpkgs_bump_sha" "$release" "$previous" "$window_start" "$data_until")
  nixpkgs_start=$(timeline_start "$nixpkgs_timeline" "$window_start")
  assert_timeline "$nixpkgs_timeline" "$release" "$previous" "$release nixpkgs timeline" "$(echo "$nixpkgs_start" | jq -r .release)"

  # --- home-manager timeline ---
  local hm_query_start hm_commits_raw hm_commit_count hm_candidates hm_timeline hm_start
  hm_query_start=$(jqpn '$s | iso2epoch | (. - 3*86400) | epoch2iso' --arg s "$window_start")
  hm_commits_raw=$(gh api --paginate --slurp "repos/$HM_REPO/commits?sha=master&since=${hm_query_start}&until=${data_until}&per_page=100" | jq -c 'add // []')
  hm_commit_count=$(echo "$hm_commits_raw" | jq 'length')
  [[ "$hm_commit_count" -le "$MAX_HM_COMMITS" ]] ||
    die "$release: home-manager master has $hm_commit_count commits in [$hm_query_start,$data_until], more than $MAX_HM_COMMITS; stopping instead of making that many compares"
  echo "  home-manager commits in window: $hm_commit_count" >&2
  hm_candidates=$(echo "$hm_commits_raw" | jq -c '[.[] | {rev: .sha, at: .commit.committer.date}]')
  hm_timeline=$(revision_timeline "$hm_candidates" "$HM_REPO" "$hm_bump_sha" "$release" "$previous" "$window_start" "$data_until")
  hm_start=$(timeline_start "$hm_timeline" "$window_start")
  assert_timeline "$hm_timeline" "$release" "$previous" "$release home-manager timeline" "$(echo "$hm_start" | jq -r .release)"

  echo "  nixpkgs timeline: $(echo "$nixpkgs_timeline" | jq 'length') entries, start release $(echo "$nixpkgs_start" | jq -r .release)" >&2
  echo "  home-manager timeline: $(echo "$hm_timeline" | jq 'length') entries, start release $(echo "$hm_start" | jq -r .release)" >&2

  # --- 27.05 actual outcome ---
  local actual_json="null"
  if [[ "$release" == "27.05" ]]; then
    local pr_nixpkgs pr_hm
    pr_nixpkgs=$(gh pr view 3033 -R "$WATCH_REPO" --json createdAt,mergedAt,closedAt)
    pr_hm=$(gh pr view 3065 -R "$WATCH_REPO" --json createdAt,mergedAt,closedAt)
    actual_json=$(jqpn '
      {
        prs: [
          ($nixpkgs + {number: 3033, input: "nixpkgs"}),
          ($hm + {number: 3065, input: "home-manager"})
        ] | map({number, input, created: .createdAt, merged: .mergedAt, closed: .closedAt})
      }
    ' --argjson nixpkgs "$pr_nixpkgs" --argjson hm "$pr_hm")
  fi

  local fetched_at
  fetched_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  jqpn '
    {
      release: $release,
      previous_release: $previous,
      bumps: {nixpkgs: $nixpkgs_bump_sha, "home-manager": $hm_bump_sha},
      crossings: {nixpkgs: $nixpkgs_crossing, "home-manager": $hm_crossing},
      window: $window,
      data_until: $data_until,
      start: {nixpkgs: $nixpkgs_start, "home-manager": $hm_start},
      timelines: {nixpkgs: $nixpkgs_timeline, "home-manager": $hm_timeline},
      actual: $actual,
      source: {
        nixpkgs: ("prometheus.nixos.org /api/v1/query_range, query=channel_revision{channel=\"nixos-unstable\"}, step=3600s; a revision\u0027s first_seen is the smallest timestamp of its series; its release is \u0027" + $release + "\u0027 when `gh api repos/NixOS/nixpkgs/compare/" + $nixpkgs_bump_sha + "...<rev>` reports status ahead or identical, else \u0027" + $previous + "\u0027."),
        "home-manager": ("gh api --paginate --slurp repos/nix-community/home-manager/commits?sha=master&since=..&until=.., pages flattened into one array with `jq \u0027add // []\u0027`, one entry per commit on master in range; its release is \u0027" + $release + "\u0027 when `gh api repos/nix-community/home-manager/compare/" + $hm_bump_sha + "...<rev>` reports status ahead or identical, else \u0027" + $previous + "\u0027."),
        fetched_at: $fetched_at
      }
    }
  ' \
    --arg release "$release" --arg previous "$previous" \
    --arg nixpkgs_bump_sha "$nixpkgs_bump_sha" --arg hm_bump_sha "$hm_bump_sha" \
    --arg nixpkgs_crossing "$nixpkgs_crossing_iso" --arg hm_crossing "$hm_crossing_iso" \
    --argjson window "$window" --arg data_until "$data_until" \
    --argjson nixpkgs_start "$nixpkgs_start" --argjson hm_start "$hm_start" \
    --argjson nixpkgs_timeline "$nixpkgs_timeline" --argjson hm_timeline "$hm_timeline" \
    --argjson actual "$actual_json" \
    --arg fetched_at "$fetched_at" |
    jq -S . >"$OUT_DIR/$release.json"
}

fetch_schedule() {
  echo "== schedule.json ==" >&2
  local watch_from watch_to
  watch_from="2026-11-12T00:00:00Z"
  watch_to="$DATA_UNTIL"
  local runs_raw runs_filtered watch_runs
  runs_raw=$(gh run list -R "$WATCH_REPO" --workflow flake-input-watch.yaml --event schedule --limit 1000 --json createdAt)
  runs_filtered=$(echo "$runs_raw" | jqp '
    [.[] | .createdAt]
    | map(select(. >= $from and . <= $to))
    | sort
  ' --arg from "$watch_from" --arg to "$watch_to")
  local count
  count=$(echo "$runs_filtered" | jq 'length')
  [[ "$count" -gt 0 ]] || die "schedule.json: no scheduled flake-input-watch runs found in range"
  watch_runs=$(echo "$runs_filtered" | jqp '
    . as $sorted
    | ($sorted[0] | iso2epoch) as $first_epoch
    | {
        first: $sorted[0],
        last: $sorted[-1],
        from: $from,
        to: $to,
        count: ($sorted | length),
        offset_seconds: ($sorted | map((. | iso2epoch) - $first_epoch))
      }
  ' --arg from "$watch_from" --arg to "$watch_to")
  echo "  watch runs: $(echo "$watch_runs" | jq -c '{first,last,from,to,count}')" >&2

  # ci_minutes measures, for each merged update-* PR, the time from its last
  # push to its merge -- the quantity the simulator's --ci-minutes actually
  # models (CI finishes a fixed duration after a PR's last_push). createdAt
  # would include any time the PR sat before a later refresh, which the
  # simulator never does. create-pull-request force-pushes on refresh, so a
  # PR's last commit is always its last push; fetched one PR at a time over
  # REST (repos/.../pulls/<n>/commits) rather than gh pr list's --json
  # commits, whose nested commits->authors GraphQL connections blow the
  # API's 500,000-node budget past about 45 PRs in a single list call.
  local prs_raw ci_from ci_to ci_minutes
  ci_from="2026-11-01"
  ci_to="2026-11-30"
  prs_raw=$(gh pr list -R "$WATCH_REPO" --state merged --limit 300 \
    --search "head:update- merged:${ci_from}..${ci_to}" \
    --json number,headRefName,mergedAt)
  local update_prs
  update_prs=$(echo "$prs_raw" | jq -c '[.[] | select(.headRefName | startswith("update-"))]')

  local pushes=() number
  while IFS= read -r number; do
    pushes+=("$(gh api "repos/$WATCH_REPO/pulls/$number/commits" --jq '.[-1].commit.committer.date')")
  done < <(echo "$update_prs" | jq -r '.[].number')

  local pushes_json combined
  pushes_json=$(printf '%s\n' "${pushes[@]}" | jq -R . | jq -cs .)
  combined=$(jq -cn --argjson prs "$update_prs" --argjson pushes "$pushes_json" \
    '[range(0; ($prs | length)) | {merged: $prs[.].mergedAt, push: $pushes[.]}]')

  ci_minutes=$(jqpn '
    ($combined | map(((.merged | iso2epoch) - (.push | iso2epoch)))) as $deltas
    | ([$combined, $deltas] | transpose | map(select(.[1] < 0)) | length) as $skipped
    | ([$deltas[] | select(. >= 0) / 60 | floor] | sort) as $sorted
    | {
        count: ($sorted | length),
        from: $from,
        to: $to,
        median: $sorted[($sorted | length) / 2 | floor],
        p90: $sorted[($sorted | length) * 9 / 10 | floor],
        measure: "last push (head commit committedDate) to merge",
        skipped: $skipped
      }
  ' --argjson combined "$combined" --arg from "$ci_from" --arg to "$ci_to")
  echo "  ci minutes: $(echo "$ci_minutes" | jq -c .)" >&2

  local fetched_at
  fetched_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  jqpn '
    {
      watch_runs: $watch_runs,
      ci_minutes: $ci_minutes,
      source: {
        watch_runs: ("gh run list -R fredsystems/nixos --workflow flake-input-watch.yaml --event schedule --limit 1000 --json createdAt, filtered to created between " + $watch_runs.from + " and " + $watch_runs.to + " (the latter is DATA_UNTIL)."),
        ci_minutes: "gh pr list -R fredsystems/nixos --state merged --search \u0027head:update- merged:2026-11-01..2026-11-30\u0027 --json number,headRefName,mergedAt, filtered to headRefName starting with \u0027update-\u0027, then per PR gh api repos/fredsystems/nixos/pulls/<n>/commits --jq \u0027.[-1].commit.committer.date\u0027 for its last push; minutes = floor((mergedAt - last push) / 60); a PR whose last commit postdates its merge is skipped and counted in \u0027skipped\u0027 instead (should not occur).",
        fetched_at: $fetched_at
      }
    }
  ' --argjson watch_runs "$watch_runs" --argjson ci_minutes "$ci_minutes" --arg fetched_at "$fetched_at" |
    jq -S . >"$OUT_DIR/schedule.json"
}

mkdir -p "$OUT_DIR"

for cycle in "${CYCLES[@]}"; do
  # shellcheck disable=SC2086 # word-splitting the fixed-width cycle tuple is intended
  fetch_cycle $cycle
done

fetch_schedule

echo "done: $OUT_DIR" >&2
