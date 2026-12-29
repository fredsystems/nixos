#!/usr/bin/env bash
#
# update-daloradius-test.sh -- hermetic tests for scripts/update-daloradius.sh,
# the updater update-daloradius.yaml runs weekly, using a mock curl and nix
# that serve GitHub API responses from per-ref fixture directories.
#
# No network, no Nix daemon: runs as a flake check
# (`.#checks.<system>.update-daloradius`) and as a pre-commit hook.
#
# Usage: bash scripts/tests/update-daloradius-test.sh   (from the repo root)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/update-daloradius.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The script finds its pin relative to its own location, so it runs from a
# copy inside a scratch repo.
repo="$work/repo"
pin="$repo/hosts/linux/fredvps/daloradius/source.json"
mkdir -p "$repo/scripts" "$(dirname "$pin")" "$work/bin"
cp "$SCRIPT" "$repo/scripts/update-daloradius.sh"

OLD_REV=1111111111111111111111111111111111111111
NEW_REV=2222222222222222222222222222222222222222
NEW_HASH='sha256-NEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEW0='
export OLD_REV NEW_REV NEW_HASH

# Mocks get bash's absolute path: the flake-check sandbox has no
# /usr/bin/env.
BASH_BIN="$(command -v bash)"

# curl: answers from $API/<ref>/... fixtures.
#   /releases/latest          -> $API/release.json
#   /commits/<tag>            -> $API/commit.json
#   /contents/<path>?ref=<r>  -> $API/<r>/<path>.json, else 404
#   anything with MOCK_FAIL_PATH in it -> 500
# With -f it exits 22 on a non-200; with -o/-w it writes the body and
# prints the status, as the script's two call styles expect.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
out="" fail=0 url=""
while [ $# -gt 0 ]; do
	case "$1" in
	-o) out="$2"; shift ;;
	-w | -H) shift ;;
	-*f*) fail=1 ;;
	https://*) url="$1" ;;
	esac
	shift
done
path="${url#https://api.github.com/repos/lirantal/daloradius}"
status=200 file=""
case "$path" in
/releases/latest) file="$API/release.json" ;;
/commits/*) file="$API/commit.json" ;;
/contents/*)
	p="${path#/contents/}"
	ref="${p##*\?ref=}"
	file="$API/$ref/${p%%\?ref=*}.json"
	;;
esac
if [ -n "${MOCK_FAIL_PATH:-}" ] && [[ $path == *"$MOCK_FAIL_PATH"* ]]; then
	status=500
elif [ -z "$file" ] || [ ! -f "$file" ]; then
	status=404
fi
if [ "$fail" = 1 ] && [ "$status" != 200 ]; then exit 22; fi
if [ -n "$out" ]; then
	if [ "$status" = 200 ]; then cat "$file" >"$out"; else echo '{}' >"$out"; fi
	printf '%s' "$status"
else
	cat "$file"
fi
MOCK
} >"$work/bin/curl"

{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
[ "$1 $2" = "flake prefetch" ] || exit 1
printf '{"hash": "%s"}\n' "$NEW_HASH"
MOCK
} >"$work/bin/nix"
chmod +x "$work/bin/curl" "$work/bin/nix"

export PATH="$work/bin:$PATH"

fail=0
pass() { echo "ok   $*"; }
bad() {
	echo "FAIL $*"
	fail=1
}

# One API state per case: a release, and the migrations and index script at
# each ref ("name:sha" lists; an empty list means the directory is absent).
api_state() { # tag body sha old_migrations new_migrations old_index new_index
	API="$work/api-$RANDOM"
	export API
	mkdir -p "$API/$OLD_REV/contrib/db" "$API/$NEW_REV/contrib/db"
	jq -n --arg tag "$1" --arg body "$2" \
		'{tag_name: $tag, html_url: "https://example.invalid/\($tag)", body: $body}' >"$API/release.json"
	jq -n --arg sha "$3" '{sha: $sha}' >"$API/commit.json"
	local ref list
	for ref in "$OLD_REV" "$NEW_REV"; do
		if [ "$ref" = "$OLD_REV" ]; then list="$4"; else list="$5"; fi
		[ -n "$list" ] || continue
		tr ' ' '\n' <<<"$list" | jq -R 'split(":") | {type: "file", name: .[0], sha: .[1]}' |
			jq -s '. + [{type: "dir", name: "subdir", sha: "x"}]' >"$API/$ref/contrib/db/migrations.json"
	done
	[ -z "$6" ] || jq -n --arg sha "$6" '{sha: $sha}' >"$API/$OLD_REV/contrib/db/update-performance-indexes.sql.json"
	[ -z "$7" ] || jq -n --arg sha "$7" '{sha: $sha}' >"$API/$NEW_REV/contrib/db/update-performance-indexes.sql.json"
}

write_pin() { # version
	jq -n --arg v "$1" --arg r "$OLD_REV" '{version: $v, rev: $r, hash: "sha256-OLD"}' >"$pin"
}

notes="$work/notes.md"
run() {
	rm -f "$notes"
	set +e
	DALORADIUS_NOTES="$notes" bash "$repo/scripts/update-daloradius.sh" >"$work/out" 2>&1
	rc=$?
	set -e
}

# --- 1. already current: exit 0, nothing written --------------------------
write_pin 2.4
api_state 2.4 "" "$NEW_REV" "" "" "" ""
before="$(cat "$pin")"
run
if [ "$rc" = 0 ]; then pass "current: exit 0"; else bad "current: exit $rc"; fi
if [ "$(cat "$pin")" = "$before" ]; then pass "current: pin untouched"; else bad "current: pin changed"; fi
if [ ! -e "$notes" ]; then pass "current: no notes"; else bad "current: notes written"; fi

# --- 2. old pin predates migrations/ (404), new release adds them ---------
write_pin 2.2
api_state 2.4 "Fixes an SQL injection." "$NEW_REV" "" \
	"2026-01-b.sql:aa 2026-01-a.sql:bb" "" "ii"
run
if [ "$rc" = 2 ]; then pass "no old migrations dir: exit 2"; else bad "no old migrations dir: exit $rc ($(cat "$work/out"))"; fi
if [ "$(jq -c . "$pin")" = "{\"version\":\"2.4\",\"rev\":\"$NEW_REV\",\"hash\":\"$NEW_HASH\"}" ]; then pass "pin rewritten to tag, commit and hash"; else bad "pin is $(jq -c . "$pin")"; fi
if grep -q '^### Migrations that will run on deploy' "$notes"; then pass "migrations heading present"; else bad "no migrations heading"; fi
if [ "$(grep -o 'migrations/2026-01-[ab].sql' "$notes" | tr '\n' ' ')" = "migrations/2026-01-a.sql migrations/2026-01-b.sql " ]; then pass "added migrations listed in order"; else bad "added list: $(grep migrations/ "$notes")"; fi
if grep -q 'subdir' "$notes"; then bad "a directory was listed as a migration"; else pass "directories ignored"; fi
if grep -q '^\*\*The release notes mention security fixes' "$notes"; then pass "security flagged"; else bad "security not flagged"; fi
if grep -q 'Needs a look' "$notes"; then bad "new index script reported as changed"; else pass "new index script not flagged"; fi

# --- 3. nothing new, an edited migration, a changed index -----------------
write_pin 2.4
api_state 2.5 "Bug fixes." "$NEW_REV" "a.sql:11 b.sql:22" "a.sql:11 b.sql:99" "ii" "jj"
run
if [ "$rc" = 2 ]; then pass "edits only: exit 2"; else bad "edits only: exit $rc"; fi
if grep -q '^No new migrations\.' "$notes"; then pass "no new migrations stated"; else bad "no-new-migrations line missing"; fi
if grep -q '^### Migrations that will run' "$notes"; then bad "migrations heading without migrations"; else pass "no migrations heading"; fi
if grep -q 'b\.sql. was edited upstream' "$notes"; then pass "edited migration flagged"; else bad "edited migration not flagged"; fi
if grep -q 'a\.sql. was edited' "$notes"; then bad "unchanged migration flagged"; else pass "unchanged migration not flagged"; fi
if grep -q 'update-performance-indexes.sql changed' "$notes"; then pass "changed index script flagged"; else bad "index change not flagged"; fi
if grep -q 'security' "$notes"; then bad "security flagged without cause"; else pass "no false security flag"; fi

# --- 4. collation: join must see the same C order the lists are sorted in --
write_pin 2.4
api_state 2.5 "" "$NEW_REV" "b.sql:1" "Z.sql:2 b.sql:1" "" ""
LC_ALL=en_US.UTF-8 run
if [ "$rc" = 2 ]; then pass "locale: exit 2"; else bad "locale: exit $rc"; fi
if [ "$(grep -o 'migrations/[A-Za-z]*\.sql' "$notes" | tr '\n' ' ')" = "migrations/Z.sql " ]; then pass "locale: only the new migration listed"; else bad "locale: listed $(grep migrations/ "$notes")"; fi

# --- 5. migrations that are not SQL: new and edited ones are called out ----
write_pin 2.4
api_state 2.5 "" "$NEW_REV" "README.md:1 a.sql:1 old.php:1 same.php:1" \
	"README.md:2 a.sql:1 b.sql:1 new.php:1 old.php:2 same.php:1" "" ""
run
if [ "$rc" = 2 ]; then pass "php: exit 2"; else bad "php: exit $rc ($(cat "$work/out"))"; fi
if grep -q '^### Unreviewed migrations' "$notes"; then pass "php: heading present"; else bad "php: no heading"; fi
if [ "$(sed -n '/^### Unreviewed/,$p' "$notes" | grep -o 'migrations/[a-z]*\.[a-z]*' | tr '\n' ' ')" = "migrations/new.php migrations/old.php " ]; then pass "php: new and edited listed, unchanged not"; else bad "php: listed $(grep migrations/ "$notes")"; fi
if [ "$(sed -n '/^### Migrations that will run/,/^###* Unreviewed/p' "$notes" | grep -o 'migrations/[a-z]*\.[a-z]*' | tr '\n' ' ')" = "migrations/b.sql " ]; then pass "php: only SQL listed as running"; else bad "php: run list wrong"; fi
if grep -q 'README' "$notes"; then bad "README listed as a migration"; else pass "README ignored"; fi

write_pin 2.4
api_state 2.5 "" "$NEW_REV" "a.sql:1 same.php:1" "a.sql:1 same.php:1" "" ""
run
if grep -q 'Unreviewed' "$notes"; then bad "unchanged php flagged"; else pass "unchanged php not flagged"; fi

# --- 6. failures leave the pin alone --------------------------------------
write_pin 2.4
api_state 2.5 "" "$NEW_REV" "a.sql:1" "a.sql:1" "" ""
before="$(cat "$pin")"
MOCK_FAIL_PATH="contrib/db/migrations" run
if [ "$rc" = 1 ]; then pass "API error: exit 1"; else bad "API error: exit $rc"; fi
if [ "$(cat "$pin")" = "$before" ]; then pass "API error: pin untouched"; else bad "API error: pin changed"; fi

api_state 2.5 "" "not-a-commit" "" "" "" ""
run
if [ "$rc" = 1 ]; then pass "bad commit id: exit 1"; else bad "bad commit id: exit $rc"; fi
if [ "$(cat "$pin")" = "$before" ]; then pass "bad commit id: pin untouched"; else bad "bad commit id: pin changed"; fi

exit "$fail"
