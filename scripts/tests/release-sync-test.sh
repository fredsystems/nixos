#!/usr/bin/env bash
#
# release-sync-test.sh -- hermetic tests for scripts/release-sync.sh: the
# `decide` rule (Plan 09, "One rule, at update time") and the `releases`
# reader, against fixture source trees
# (scripts/tests/fixtures/release-sync/sources/) and a stubbed
# RELEASE_SYNC_PREFETCH. No network, no gh, no nix flake update.
#
# Runs as a flake check (`.#checks.<system>.release-sync`) and a pre-commit
# hook.
#
# Usage: bash scripts/tests/release-sync-test.sh   (from the repo root)

# File-wide: several expected JSON literals below carry a release wrapped in
# literal backticks (release-sync.sh's own title format), which shellcheck
# mistakes for unexpanded command substitution inside single quotes.
# shellcheck disable=SC2016
set -euo pipefail

# Run from a git hook (pre-commit at `git commit` time), git exports
# GIT_INDEX_FILE, GIT_DIR and friends. Left set, a git command run by this
# suite (or a script it calls) would act on the repository being committed
# instead of anything scratch. This suite runs no git itself, but the
# unsetting is cheap and matches flake-watch-test.sh.
for var in $(env | sed -n 's/^\(GIT_[A-Za-z0-9_]*\)=.*/\1/p'); do
    unset "$var"
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RS="$ROOT/scripts/release-sync.sh"
FIXTURES="$ROOT/scripts/tests/fixtures/release-sync/sources"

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
has() { # name needle haystack
    if [[ "$3" == *"$2"* ]]; then ok; else bad "$1" "missing: $2" "in:      ${3//$'\n'/ | }"; fi
}

# ---------------------------------------------------------------------------
# A hermetic policy: group "pair" of nixpkgs (lib/.version) and
# home-manager (release.json, .release).
# ---------------------------------------------------------------------------

cat >"$T/policy.json" <<'EOF'
{
  "release_sync": [
    {
      "group": "pair",
      "inputs": {
        "nixpkgs": { "file": "lib/.version" },
        "home-manager": { "file": "release.json", "jq": ".release" }
      }
    }
  ]
}
EOF

decide() { # trigger releases-file open-prs-file
    bash "$RS" decide --policy "$T/policy.json" --group pair \
        --trigger "$1" --releases "$2" --open-prs "$3"
}

# "num:headRefName:labelled(true/false):crossRepo(true/false)" ... -> a
# `gh pr list --json number,headRefName,labels,isCrossRepository`-shaped array.
prs_json() {
    local spec num branch labelled cross out='[]'
    for spec in "$@"; do
        IFS=: read -r num branch labelled cross <<<"$spec"
        out="$(jq -c --argjson n "$num" --arg h "$branch" --argjson l "$labelled" --argjson x "$cross" '
            . + [{
                number: $n,
                headRefName: $h,
                labels: (if $l then [{name: "release-sync"}] else [] end),
                isCrossRepository: $x
            }]
        ' <<<"$out")"
    done
    printf '%s\n' "$out"
}

echo '[]' >"$T/no-prs.json"

# Normal week: every input on the same release everywhere.
cat >"$T/rel-normal.json" <<'EOF'
{"main":{"home-manager":"26.11","nixpkgs":"26.11"},"upstream":{"home-manager":"26.11","nixpkgs":"26.11"}}
EOF

# nixpkgs crossed upstream; home-manager has not (on main or upstream).
cat >"$T/rel-nixpkgs-crossed.json" <<'EOF'
{"main":{"home-manager":"26.11","nixpkgs":"26.11"},"upstream":{"home-manager":"26.11","nixpkgs":"27.05"}}
EOF

# Both upstreams crossed; main still on the old release for both.
cat >"$T/rel-both-crossed.json" <<'EOF'
{"main":{"home-manager":"26.11","nixpkgs":"26.11"},"upstream":{"home-manager":"27.05","nixpkgs":"27.05"}}
EOF

# home-manager crossed upstream first; nixpkgs has not.
cat >"$T/rel-hm-crossed.json" <<'EOF'
{"main":{"home-manager":"26.11","nixpkgs":"26.11"},"upstream":{"home-manager":"27.05","nixpkgs":"26.11"}}
EOF

# The controlling PR's own bump already landed on main for both; upstream
# has not moved further.
cat >"$T/rel-done.json" <<'EOF'
{"main":{"home-manager":"27.05","nixpkgs":"27.05"},"upstream":{"home-manager":"27.05","nixpkgs":"27.05"}}
EOF

# ---------------------------------------------------------------------------
# 1. Normal week, either trigger: normal, no extras, no label.
# ---------------------------------------------------------------------------

eq "1a: normal week, trigger nixpkgs" \
    '{"close":[],"commit_message":null,"controlling_pr":null,"extras":[],"label":null,"mode":"normal","primary":"nixpkgs","release":null,"title":null,"waiting_on":null}' \
    "$(decide nixpkgs "$T/rel-normal.json" "$T/no-prs.json")"
eq "1b: normal week, trigger home-manager" \
    '{"close":[],"commit_message":null,"controlling_pr":null,"extras":[],"label":null,"mode":"normal","primary":"home-manager","release":null,"title":null,"waiting_on":null}' \
    "$(decide home-manager "$T/rel-normal.json" "$T/no-prs.json")"

# ---------------------------------------------------------------------------
# 2. nixpkgs crosses, no controlling PR: sync, primary nixpkgs, no extras,
#    label add, waiting on home-manager.
# ---------------------------------------------------------------------------

eq "2: nixpkgs crosses, no PRs" \
    '{"close":[],"commit_message":"chore(flake/nixpkgs): release sync to 27.05, waiting on home-manager","controlling_pr":null,"extras":[],"label":"add","mode":"sync","primary":"nixpkgs","release":"27.05","title":"chore(flake/nixpkgs): release sync to `27.05`, waiting on home-manager","waiting_on":"home-manager"}' \
    "$(decide nixpkgs "$T/rel-nixpkgs-crossed.json" "$T/no-prs.json")"

# ---------------------------------------------------------------------------
# 3. Waiting phase, home-manager trigger, controlling PR open: normal
#    update-home-manager (home-manager's upstream already matches nixpkgs'
#    release on main, so updating it alone keeps them matching).
# ---------------------------------------------------------------------------

prs_json "10:update-nixpkgs:true:false" >"$T/controlling-nixpkgs-10.json"

eq "3: waiting phase, trigger home-manager, controlling PR #10 open" \
    '{"close":[],"commit_message":null,"controlling_pr":10,"extras":[],"label":null,"mode":"normal","primary":"home-manager","release":null,"title":null,"waiting_on":null}' \
    "$(decide home-manager "$T/rel-nixpkgs-crossed.json" "$T/controlling-nixpkgs-10.json")"

# ---------------------------------------------------------------------------
# 4. home-manager crosses, controlling PR open: sync, primary nixpkgs,
#    extras home-manager, complete title.
# ---------------------------------------------------------------------------

eq "4: home-manager crosses too, controlling PR #10 open" \
    '{"close":[],"commit_message":"chore(flake/nixpkgs+home-manager): release sync to 27.05","controlling_pr":10,"extras":["home-manager"],"label":"add","mode":"sync","primary":"nixpkgs","release":"27.05","title":"chore(flake/nixpkgs+home-manager): release sync to `27.05`","waiting_on":null}' \
    "$(decide home-manager "$T/rel-both-crossed.json" "$T/controlling-nixpkgs-10.json")"

# ---------------------------------------------------------------------------
# 5. As 4, with an open update-home-manager PR: also closes it.
# ---------------------------------------------------------------------------

prs_json "10:update-nixpkgs:true:false" "11:update-home-manager:false:false" >"$T/controlling-10-plus-11.json"

eq "5: as 4, plus an open unlabelled update-home-manager PR #11" \
    '{"close":[11],"commit_message":"chore(flake/nixpkgs+home-manager): release sync to 27.05","controlling_pr":10,"extras":["home-manager"],"label":"add","mode":"sync","primary":"nixpkgs","release":"27.05","title":"chore(flake/nixpkgs+home-manager): release sync to `27.05`","waiting_on":null}' \
    "$(decide home-manager "$T/rel-both-crossed.json" "$T/controlling-10-plus-11.json")"

# ---------------------------------------------------------------------------
# 6. home-manager crosses first: the mirror of 2.
# ---------------------------------------------------------------------------

eq "6: home-manager crosses first, no PRs" \
    '{"close":[],"commit_message":"chore(flake/home-manager): release sync to 27.05, waiting on nixpkgs","controlling_pr":null,"extras":[],"label":"add","mode":"sync","primary":"home-manager","release":"27.05","title":"chore(flake/home-manager): release sync to `27.05`, waiting on nixpkgs","waiting_on":"nixpkgs"}' \
    "$(decide home-manager "$T/rel-hm-crossed.json" "$T/no-prs.json")"

# ---------------------------------------------------------------------------
# 7. Both triggers of a weekly run in sequence: the second's output
#    refreshes the first's controlling PR.
# ---------------------------------------------------------------------------

FIRST="$(decide nixpkgs "$T/rel-both-crossed.json" "$T/no-prs.json")"
eq "7a: weekly run, trigger nixpkgs first, both upstreams crossed, no PRs" \
    '{"close":[],"commit_message":"chore(flake/nixpkgs+home-manager): release sync to 27.05","controlling_pr":null,"extras":["home-manager"],"label":"add","mode":"sync","primary":"nixpkgs","release":"27.05","title":"chore(flake/nixpkgs+home-manager): release sync to `27.05`","waiting_on":null}' \
    "$FIRST"

# nixpkgs became primary above, so its PR is update-nixpkgs: simulate it
# existing, labelled, as #20.
prs_json "20:update-nixpkgs:true:false" >"$T/controlling-nixpkgs-20.json"
eq "7b: weekly run, trigger home-manager second, controlling PR #20 now open" \
    '{"close":[],"commit_message":"chore(flake/nixpkgs+home-manager): release sync to 27.05","controlling_pr":20,"extras":["home-manager"],"label":"add","mode":"sync","primary":"nixpkgs","release":"27.05","title":"chore(flake/nixpkgs+home-manager): release sync to `27.05`","waiting_on":null}' \
    "$(decide home-manager "$T/rel-both-crossed.json" "$T/controlling-nixpkgs-20.json")"

# ---------------------------------------------------------------------------
# 8. Controlling PR open, main already matching: normal, label remove.
# ---------------------------------------------------------------------------

eq "8: controlling PR #10 open, main already caught up" \
    '{"close":[],"commit_message":null,"controlling_pr":10,"extras":[],"label":"remove","mode":"normal","primary":"nixpkgs","release":null,"title":null,"waiting_on":null}' \
    "$(decide nixpkgs "$T/rel-done.json" "$T/controlling-nixpkgs-10.json")"

# ---------------------------------------------------------------------------
# 9. Both crossed upstream, no PR open, trigger home-manager: sync with the
#    partner included.
# ---------------------------------------------------------------------------

eq "9: both crossed, no PRs, trigger home-manager" \
    '{"close":[],"commit_message":"chore(flake/home-manager+nixpkgs): release sync to 27.05","controlling_pr":null,"extras":["nixpkgs"],"label":"add","mode":"sync","primary":"home-manager","release":"27.05","title":"chore(flake/home-manager+nixpkgs): release sync to `27.05`","waiting_on":null}' \
    "$(decide home-manager "$T/rel-both-crossed.json" "$T/no-prs.json")"

# ---------------------------------------------------------------------------
# 10. As 9, with the partner's own update PR open: also closes it.
# ---------------------------------------------------------------------------

prs_json "12:update-nixpkgs:false:false" >"$T/open-nixpkgs-12.json"

eq "10: as 9, plus an open unlabelled update-nixpkgs PR #12" \
    '{"close":[12],"commit_message":"chore(flake/home-manager+nixpkgs): release sync to 27.05","controlling_pr":null,"extras":["nixpkgs"],"label":"add","mode":"sync","primary":"home-manager","release":"27.05","title":"chore(flake/home-manager+nixpkgs): release sync to `27.05`","waiting_on":null}' \
    "$(decide home-manager "$T/rel-both-crossed.json" "$T/open-nixpkgs-12.json")"

# ---------------------------------------------------------------------------
# 11. A cross-repository PR labelled release-sync is not the controlling PR.
# ---------------------------------------------------------------------------

prs_json "99:update-nixpkgs:true:true" >"$T/cross-repo-99.json"

eq "11: a cross-repository labelled PR is ignored (same as case 2)" \
    '{"close":[],"commit_message":"chore(flake/nixpkgs): release sync to 27.05, waiting on home-manager","controlling_pr":null,"extras":[],"label":"add","mode":"sync","primary":"nixpkgs","release":"27.05","title":"chore(flake/nixpkgs): release sync to `27.05`, waiting on home-manager","waiting_on":"home-manager"}' \
    "$(decide nixpkgs "$T/rel-nixpkgs-crossed.json" "$T/cross-repo-99.json")"

# ---------------------------------------------------------------------------
# 12. Two labelled controlling PRs: decide exits non-zero with "more than
#     one controlling PR".
# ---------------------------------------------------------------------------

prs_json "10:update-nixpkgs:true:false" "20:update-home-manager:true:false" >"$T/two-controlling.json"

set +e
OUT="$(decide nixpkgs "$T/rel-both-crossed.json" "$T/two-controlling.json" 2>&1)"
RC=$?
set -e
eq "12: two controlling PRs is an error" 2 "$RC"
has "12: names the problem" "more than one controlling PR" "$OUT"

# ---------------------------------------------------------------------------
# 13. Trigger not in group: non-zero.
# ---------------------------------------------------------------------------

set +e
OUT="$(decide nope "$T/rel-normal.json" "$T/no-prs.json" 2>&1)"
RC=$?
set -e
eq "13: trigger not in group is an error" 2 "$RC"
has "13: names the trigger" "nope" "$OUT"

# ---------------------------------------------------------------------------
# releases: fixture source trees, a stubbed RELEASE_SYNC_PREFETCH
# ---------------------------------------------------------------------------

# Maps the rev in a `github:o/r/<rev>` ref to a fixture directory and prints
# {"storePath": "<dir>"}, standing in for `nix flake prefetch --json`. Like
# nix with an uncached source, it also reports progress on stderr, which
# must not reach the JSON.
{
    printf '#!%s\n' "$(command -v bash)"
    cat <<EOF
ref="\${*: -1}"
echo "unpacking '\$ref' into the tarball cache..." >&2
rev="\${ref##*/}"
case "\$rev" in
  nixpkgs-old) dir="$FIXTURES/nixpkgs-old" ;;
  nixpkgs-new) dir="$FIXTURES/nixpkgs-new" ;;
  hm-old) dir="$FIXTURES/hm-old" ;;
  hm-new) dir="$FIXTURES/hm-new" ;;
  *) echo "unknown rev: \$rev" >&2; exit 1 ;;
esac
printf '{"storePath":"%s"}\n' "\$dir"
EOF
} >"$T/fake-prefetch"
chmod +x "$T/fake-prefetch"

releases() { # main-lock upstream-lock
    RELEASE_SYNC_PREFETCH="$T/fake-prefetch" bash "$RS" releases \
        --policy "$T/policy.json" --group pair --main-lock "$1" --upstream-lock "$2"
}

mklock() { # file nixpkgs-rev home-manager-rev
    cat >"$1" <<EOF
{
  "nodes": {
    "root": { "inputs": { "nixpkgs": "nixpkgs", "home-manager": "home-manager" } },
    "nixpkgs": { "locked": { "type": "github", "owner": "o", "repo": "nixpkgs", "rev": "$2" } },
    "home-manager": { "locked": { "type": "github", "owner": "o", "repo": "home-manager", "rev": "$3" } }
  },
  "root": "root",
  "version": 7
}
EOF
}

# main: both old revisions. upstream: nixpkgs has moved, home-manager has
# not -- the trailing newline in nixpkgs-new/lib/.version is trimmed.
mklock "$T/main.lock" nixpkgs-old hm-old
mklock "$T/upstream.lock" nixpkgs-new hm-old

eq "releases: main and upstream releases, trimmed" \
    '{"main":{"home-manager":"26.11","nixpkgs":"26.11"},"upstream":{"home-manager":"26.11","nixpkgs":"27.05"}}' \
    "$(releases "$T/main.lock" "$T/upstream.lock")"

# A follows input (array-valued root input) is not a plain lock reference.
cat >"$T/follows.lock" <<EOF
{
  "nodes": {
    "root": { "inputs": { "nixpkgs": ["home-manager", "nixpkgs"], "home-manager": "home-manager" } },
    "home-manager": { "locked": { "type": "github", "owner": "o", "repo": "home-manager", "rev": "hm-old" } }
  },
  "root": "root",
  "version": 7
}
EOF

set +e
OUT="$(releases "$T/follows.lock" "$T/follows.lock" 2>&1)"
RC=$?
set -e
eq "releases: a follows input is an error" 2 "$RC"
has "releases: names the follows input" "nixpkgs" "$OUT"

# A non-GitHub locked node (e.g. a tarball input) is also an error.
cat >"$T/nongithub.lock" <<EOF
{
  "nodes": {
    "root": { "inputs": { "nixpkgs": "nixpkgs", "home-manager": "home-manager" } },
    "nixpkgs": { "locked": { "type": "tarball", "url": "https://example/x.tar.gz" } },
    "home-manager": { "locked": { "type": "github", "owner": "o", "repo": "home-manager", "rev": "hm-old" } }
  },
  "root": "root",
  "version": 7
}
EOF

set +e
OUT="$(releases "$T/nongithub.lock" "$T/nongithub.lock" 2>&1)"
RC=$?
set -e
eq "releases: a non-github locked node is an error" 2 "$RC"
has "releases: names the offending input" "nixpkgs" "$OUT"

printf '%d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
