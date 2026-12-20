#!/usr/bin/env bash
#
# check-ignore-pulls-test.sh -- hermetic tests for scripts/check-ignore-pulls.sh,
# using a mock gh.
#
# The contract under test: open passes; merged, closed and not-found are STALE
# (exit 1); a failed lookup or a malformed list is an ERROR (exit 2) and never
# reads as a pass; every entry is reported even after a failure.
#
# No network: runs as a flake check (`.#checks.<system>.check-ignore-pulls`)
# and as a pre-commit hook.
#
# Usage: bash scripts/tests/check-ignore-pulls-test.sh   (from the repo root)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/check-ignore-pulls.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/gh"
list="$work/list.json"

BASH_BIN="$(command -v bash)"

# gh api repos/<o>/<r>/pulls/<n> --jq <filter>: answers from
# $MOCK_GH/<path with / replaced by _>. __404__ / __502__ fail like gh does; a
# missing file is a 502 (an unexpected call).
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
[ "$1" = api ] || exit 64
filter=.
[ "${3:-}" = --jq ] && filter="$4"
body="$(cat "$MOCK_GH/$(tr '/' '_' <<<"$2")" 2>/dev/null || echo __502__)"
case "$body" in
__404__) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
__502__) echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1 ;;
esac
jq -r "$filter" <<<"$body"
MOCK
} >"$work/bin/gh"
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH" MOCK_GH="$work/gh"

FAIL=0
bad() {
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s\n' "$*" >&2
}

# pr <owner/repo> <number> <body>
pr() {
	printf '%s\n' "$3" >"$MOCK_GH/$(tr '/' '_' <<<"repos/$1/pulls/$2")"
}

OPEN='{"state": "open", "merged_at": null}'
CLOSED='{"state": "closed", "merged_at": null}'
MERGED='{"state": "closed", "merged_at": "2026-12-01T00:00:00Z"}'

reset() {
	rm -f "$MOCK_GH"/*
}

list_of() {
	jq -n '$ARGS.positional' --args "$@" >"$list"
}

# expect <name> <exit status> <grep pattern for output>...
expect() {
	local name="$1" want="$2" status=0
	shift 2
	bash "$SCRIPT" "$list" >"$work/out" 2>&1 || status=$?
	[ "$status" -eq "$want" ] || bad "$name: exit $status, expected $want: $(cat "$work/out")"
	for pattern in "$@"; do
		grep -q -- "$pattern" "$work/out" || bad "$name: no line matching '$pattern' in: $(cat "$work/out")"
	done
}

reset
pr o/a 1 "$OPEN"
pr o/b 2 "$OPEN"
list_of 'o/a#1' 'o/b#2'
expect 'all open' 0 'OK:    o/a#1: open' 'OK:    o/b#2: open'

reset
pr o/a 1 "$OPEN"
pr o/a 2 "$MERGED"
pr o/a 3 "$CLOSED"
list_of 'o/a#1' 'o/a#2' 'o/a#3'
expect 'merged and closed are stale' 1 'STALE: o/a#2: merged' 'STALE: o/a#3: closed' 'OK:    o/a#1'

# The docker-jareo case: a typo'd repository is a 404 and must fail, not warn.
reset
pr o/a 1 "$OPEN"
pr o/typo 6 __404__
list_of 'o/typo#6' 'o/a#1'
expect 'not found is stale' 1 'STALE: o/typo#6: not found' 'OK:    o/a#1'

# A failed lookup is an error and wins over stale; later entries still run.
reset
pr o/a 1 __502__
pr o/a 2 "$MERGED"
pr o/a 3 "$OPEN"
list_of 'o/a#1' 'o/a#2' 'o/a#3'
expect 'lookup failure' 2 'ERROR: o/a#1: lookup failed' 'STALE: o/a#2' 'OK:    o/a#3'

reset
pr o/a 1 '{"state": "weird", "merged_at": null}'
list_of 'o/a#1'
expect 'unexpected state' 2 "ERROR: o/a#1: unexpected state 'weird'"

# Malformed entries fail the whole run before any lookup: every one is
# reported, and no valid entry is looked up (o/a#1 has no mock, so a lookup
# would show up as a 502 ERROR line).
reset
list_of 'o/a#1' 'not-a-pull' 'o/a#x'
expect 'malformed entry' 2 'ERROR: "not-a-pull": not of the form' 'ERROR: "o/a#x": not of the form' 'nothing was checked'
grep -q 'o/a#1' "$work/out" && bad "malformed entry: looked up o/a#1"

# An empty string used to be skipped as a blank line, reporting success.
reset
list_of ''
expect 'empty string' 2 'ERROR: "": not of the form'

# An embedded newline used to split into two lookups, each valid on its own.
reset
pr o/a 1 "$OPEN"
pr o/b 2 "$OPEN"
jq -n '["o/a#1\no/b#2"]' >"$list"
expect 'embedded newline' 2 'ERROR: "o/a#1\\no/b#2": not of the form'
grep -q '^OK:' "$work/out" && bad "embedded newline: looked up the halves"

# A trailing newline is malformed too (a ^..$ match would accept it).
reset
pr o/a 1 "$OPEN"
jq -n '["o/a#1\n"]' >"$list"
expect 'trailing newline' 2 'not of the form'

reset
echo '[' >"$list"
expect 'unparsable list' 2 'is not a JSON array of strings'
echo '{"a": 1}' >"$list"
expect 'not an array' 2 'is not a JSON array of strings'
echo '[1, 2]' >"$list"
expect 'not strings' 2 'is not a JSON array of strings'

reset
echo '[]' >"$list"
expect 'empty list' 0 'All ignored pull requests are still open'

# --prune: removes exactly the stale entries, keeps order and formatting.
reset
pr o/a 1 "$OPEN"
pr o/a 2 "$MERGED"
pr o/a 3 "$OPEN"
pr o/typo 6 __404__
list_of 'o/a#1' 'o/a#2' 'o/typo#6' 'o/a#3'
status=0
bash "$SCRIPT" --prune "$list" >"$work/out" 2>&1 || status=$?
[ "$status" -eq 1 ] || bad "prune: exit $status, expected 1: $(cat "$work/out")"
printf '[\n  "o/a#1",\n  "o/a#3"\n]\n' >"$work/want.json"
cmp -s "$list" "$work/want.json" || bad "prune: list is $(cat "$list")"

# --prune with nothing stale leaves the file byte-for-byte alone.
reset
pr o/a 1 "$OPEN"
printf '[\n  "o/a#1"\n]\n' >"$list"
cp "$list" "$work/before.json"
status=0
bash "$SCRIPT" --prune "$list" >"$work/out" 2>&1 || status=$?
[ "$status" -eq 0 ] || bad "prune clean: exit $status, expected 0"
cmp -s "$list" "$work/before.json" || bad "prune clean: list changed to $(cat "$list")"

# --prune never writes when a lookup failed, even with stale entries found.
reset
pr o/a 1 __502__
pr o/a 2 "$MERGED"
list_of 'o/a#1' 'o/a#2'
cp "$list" "$work/before.json"
status=0
bash "$SCRIPT" --prune "$list" >"$work/out" 2>&1 || status=$?
[ "$status" -eq 2 ] || bad "prune error: exit $status, expected 2"
cmp -s "$list" "$work/before.json" || bad "prune error: list changed to $(cat "$list")"
ls "$work"/list.json.* >/dev/null 2>&1 && bad "prune: left a temp file behind"

# The real list must at least parse and be well-formed.
jq -e 'type == "array" and all(type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+$"))' \
	"$ROOT/modules/monitoring/master/github-ci-ignore-pulls.json" >/dev/null ||
	bad 'github-ci-ignore-pulls.json is not a list of owner/repo#number strings'

if [ "$FAIL" -ne 0 ]; then
	echo "check-ignore-pulls-test: $FAIL failure(s)" >&2
	exit 1
fi
echo "check-ignore-pulls-test: all cases passed"
