#!/usr/bin/env bash
# scripts/release-sync.sh
#
# The decision logic for Plan 09
# (agent-docs/plans/PLAN_09_RELEASE_SYNC.md): keeping nixpkgs
# (nixos-unstable) and home-manager (master) on the same release across the
# few weeks a year their releases differ. Read by
# .github/workflows/update-flakes.yaml; tested by
# scripts/tests/release-sync-test.sh. IO (releases) and decision (decide)
# are separate subcommands so the decision can be tested without network.
#
# Usage:
#   release-sync.sh releases --policy FILE --group NAME --main-lock FILE
#                    --upstream-lock FILE
#   release-sync.sh decide --policy FILE --group NAME --trigger INPUT
#                    --releases FILE --open-prs FILE
#
# `releases`: for each input in the policy's release_sync group NAME, reads
# its release on `main` (--main-lock) and at its upstream head
# (--upstream-lock): `nix flake prefetch --json
# github:<owner>/<repo>/<rev>` (from the lock's locked GitHub node) for the
# store path, then the group's `file` under that path (and `jq`, if set),
# whitespace trimmed. Prints
# {"main": {"<input>": "<release>", ...}, "upstream": {...}}.
#
# `decide`: pure -- no gh, no nix, no network. --releases is `releases`'s
# own output. --open-prs is the JSON array from `gh pr list --json
# number,headRefName,labels,isCrossRepository`. --trigger is the input
# whose update started this run (the weekly matrix, the watch's dispatch,
# a manual single_input). Implements "One rule, at update time" (see the
# plan's "Decisions"): a normal single-input PR when updating the trigger
# alone would leave the two releases matching; otherwise the trigger's PR
# becomes (or already is) the controlling PR, picking up the partner once
# it would match too, and any other open single-input PR the controlling
# PR now covers is listed to close. Prints {"mode": "normal"|"sync",
# "primary", "extras": [...], "label": "add"|"remove"|null, "title",
# "commit_message", "release", "waiting_on", "close": [...],
# "controlling_pr"}. `mode: normal` sets title/commit_message/release/
# waiting_on to null so the action's defaults apply.
#
# Environment: RELEASE_SYNC_PREFETCH overrides the `nix flake prefetch`
# command `releases` runs, word-split (default: "nix flake prefetch"), so
# tests (and a replay) can substitute a stub that maps a ref to a fixture
# directory instead of fetching it.
set -euo pipefail
# `releases` dies deep inside command substitutions nested several calls
# deep (cmd_releases -> release_on -> store_path_for); without this, a
# command-substitution subshell does not inherit -e (a long-standing bash
# default), so a `die` down there would be swallowed instead of aborting.
shopt -s inherit_errexit

usage() {
  sed -n '/^# Usage:/,/^# waiting_on to null/p' "$0" | sed 's/^# \{0,1\}//' >&2
}

die() {
  echo "ERROR: $*" >&2
  exit 2
}

[[ $# -ge 1 ]] || {
  usage
  exit 2
}
CMD="$1"
shift

declare -A ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --policy | --group | --main-lock | --upstream-lock | --trigger | --releases | --open-prs)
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

# --group and --trigger are plain strings, not files; everything else named
# here is read.
need() {
  local name
  for name in "$@"; do
    [[ -n "${ARGS[$name]:-}" ]] || die "$CMD requires --$name"
    case "$name" in
      group | trigger) ;;
      *)
        [[ -r "${ARGS[$name]}" ]] || die "--$name: no such file: ${ARGS[$name]}"
        ;;
    esac
  done
}

# The named release_sync group, as compact JSON; dies if the policy has none
# by that name.
group_json() {
  need policy group
  local g
  g="$(jq -c --arg g "${ARGS[group]}" '
    [.release_sync[]? | select(.group == $g)] | .[0] // empty
  ' "${ARGS[policy]}")"
  [[ -n "$g" ]] || die "no such release_sync group: ${ARGS[group]}"
  printf '%s\n' "$g"
}

cmd_releases() {
  need main-lock upstream-lock
  local group
  group="$(group_json)"

  local prefetch
  read -ra prefetch <<<"${RELEASE_SYNC_PREFETCH:-nix flake prefetch}"

  # Prefetched store paths, keyed by ref: a group's two locks usually name
  # different revisions, but needn't, so this avoids prefetching twice.
  declare -A store_cache=()

  store_path_for() { # ref
    local ref="$1" out err
    if [[ -z "${store_cache[$ref]:-}" ]]; then
      # stderr kept apart: nix reports progress there ("unpacking ... into
      # the tarball cache") whenever the source is not cached yet.
      err="$(mktemp)"
      if ! out="$("${prefetch[@]}" --json "$ref" 2>"$err")"; then
        die "prefetch failed for $ref: $(cat "$err")"
      fi
      rm -f "$err"
      store_cache[$ref]="$(jq -r '.storePath' <<<"$out")"
      [[ -n "${store_cache[$ref]}" && "${store_cache[$ref]}" != "null" ]] \
        || die "$ref: prefetch produced no storePath"
    fi
    printf '%s\n' "${store_cache[$ref]}"
  }

  # The input's release on one lock: its locked GitHub node, prefetched,
  # then the group's file (and jq, if set) read from the store path,
  # trimmed.
  release_on() { # lockfile input
    local lockfile="$1" input="$2"
    local node
    node="$(jq -r --arg i "$input" '
      (.nodes.root.inputs[$i]) as $n | if ($n | type) == "string" then $n else "" end
    ' "$lockfile")"
    [[ -n "$node" ]] || die "$input: not a plain input (follows?) in $lockfile"

    local type owner repo rev
    read -r type owner repo rev < <(jq -r --arg n "$node" '
      .nodes[$n].locked | "\(.type) \(.owner) \(.repo) \(.rev)"
    ' "$lockfile")
    [[ "$type" == "github" ]] || die "$input: locked node $node is not type github in $lockfile"

    local ref store
    ref="github:$owner/$repo/$rev"
    store="$(store_path_for "$ref")"

    local file jqexpr content
    file="$(jq -r --arg i "$input" '.inputs[$i].file' <<<"$group")"
    jqexpr="$(jq -r --arg i "$input" '.inputs[$i].jq // empty' <<<"$group")"
    [[ -r "$store/$file" ]] || die "$input: $store/$file not found"

    if [[ -n "$jqexpr" ]]; then
      content="$(jq -r "$jqexpr" "$store/$file")" || die "$input: jq '$jqexpr' failed on $store/$file"
    else
      content="$(cat "$store/$file")"
    fi
    content="$(printf '%s' "$content" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -n "$content" && "$content" != "null" ]] || die "$input: empty release in $store/$file"
    printf '%s\n' "$content"
  }

  local input main_json upstream_json m u
  main_json='{}'
  upstream_json='{}'
  while IFS= read -r input; do
    [[ -n "$input" ]] || continue
    m="$(release_on "${ARGS[main-lock]}" "$input")"
    u="$(release_on "${ARGS[upstream-lock]}" "$input")"
    main_json="$(jq -c --arg k "$input" --arg v "$m" '. + {($k): $v}' <<<"$main_json")"
    upstream_json="$(jq -c --arg k "$input" --arg v "$u" '. + {($k): $v}' <<<"$upstream_json")"
  done < <(jq -r '.inputs | keys_unsorted | sort | .[]' <<<"$group")

  jq -cnS --argjson main "$main_json" --argjson upstream "$upstream_json" '{main: $main, upstream: $upstream}'
}

# One jq program implements the whole rule ("One rule, at update time"):
# the controlling PR, the match test, and the normal/sync outcomes.
read -r -d '' DECIDE_JQ <<'JQ' || true
$releases[0] as $rel
| ($policy.inputs | keys | sort) as $pair
| (if ($pair | index($trigger)) == null
   then error("trigger \($trigger) not in group \($policy.group)")
   else . end)
| (($pair - [$trigger]) | .[0]) as $P
| ($openprs[0] // []) as $allprs
| [ $allprs[] | select(.isCrossRepository == false) ] as $considered
| [ $considered[]
    | select(
        (((.labels // []) | any(.name == "release-sync")))
        and (. as $pr | $pair | any(. as $x | $pr.headRefName == ("update-" + $x)))
      )
  ] as $controllingList
| (if ($controllingList | length) > 1
   then error("more than one controlling PR")
   else . end)
| ($controllingList[0] // null) as $C
| (if $C == null then null
   else first($pair[] | select(("update-" + .) == $C.headRefName))
   end) as $cX
| if ($rel.upstream[$trigger] == $rel.main[$P]) then
    {
      mode: "normal",
      primary: $trigger,
      extras: [],
      label: (if ($C != null and $cX == $trigger) then "remove" else null end),
      title: null,
      commit_message: null,
      release: null,
      waiting_on: null,
      close: [],
      controlling_pr: ($C.number // null)
    }
  else
    (if $C != null then $cX else $trigger end) as $primary
    | (($pair - [$primary]) | .[0]) as $O
    | ($rel.upstream[$O] == $rel.upstream[$primary]) as $include
    | (if $include then [$O] else [] end) as $extras
    | $rel.upstream[$primary] as $release
    | (if $include then null else $O end) as $waiting_on
    | (if $include
       then "chore(flake/\($primary)+\($O)): release sync to `\($release)`"
       else "chore(flake/\($primary)): release sync to `\($release)`, waiting on \($O)"
       end) as $title
    | ($title | gsub("`"; "")) as $commit_message
    | (([$trigger] + $extras) - [$primary]) as $closeInputs
    | [ $considered[]
        | select(
            (. as $pr | $closeInputs | any(. as $y | $pr.headRefName == ("update-" + $y)))
            and ($C == null or .number != $C.number)
          )
        | .number
      ] as $closeList
    | {
        mode: "sync",
        primary: $primary,
        extras: $extras,
        label: "add",
        title: $title,
        commit_message: $commit_message,
        release: $release,
        waiting_on: $waiting_on,
        close: ($closeList | sort),
        controlling_pr: ($C.number // null)
      }
  end
JQ

cmd_decide() {
  need trigger releases open-prs
  local group
  group="$(group_json)"

  local out
  if ! out="$(jq -cnS \
    --argjson policy "$group" \
    --arg trigger "${ARGS[trigger]}" \
    --slurpfile releases "${ARGS[releases]}" \
    --slurpfile openprs "${ARGS[open-prs]}" \
    "$DECIDE_JQ" 2>&1)"; then
    die "$out"
  fi
  printf '%s\n' "$out"
}

case "$CMD" in
  releases) cmd_releases ;;
  decide) cmd_decide ;;
  -h | --help)
    usage
    exit 0
    ;;
  *) die "unknown subcommand: $CMD (releases, decide)" ;;
esac
