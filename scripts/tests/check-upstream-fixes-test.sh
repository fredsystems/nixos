#!/usr/bin/env bash
#
# check-upstream-fixes-test.sh -- hermetic tests for
# .github/scripts/check-upstream-fixes.sh, using a mock gh and nix.
#
# The point is the split between "not resolved yet" (exit 0) and "could not
# check" (exit 2). track-upstream-fixes.yaml closes its sticky issue when the
# checker resolves nothing, so a failed lookup must never look like an
# unresolved entry.
#
# No network, no Nix daemon: runs as a flake check
# (`.#checks.<system>.check-upstream-fixes`) and as a pre-commit hook.
#
# Usage: bash scripts/tests/check-upstream-fixes-test.sh   (from the repo root)

set -euo pipefail

# Run from a git hook, git exports GIT_INDEX_FILE, GIT_DIR and friends. Left
# set, `git init` below reinitialises the repository being committed (from a
# worktree it sets core.bare = true on it) instead of the scratch one. (env +
# sed, not compgen: Nix's minimal bash has no compgen.)
for var in $(env | sed -n 's/^\(GIT_[A-Za-z0-9_]*\)=.*/\1/p'); do
    unset "$var"
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/.github/scripts/check-upstream-fixes.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The checker finds flake.lock through `git rev-parse --show-toplevel`, so it
# runs from a scratch repository.
repo="$work/repo"
mkdir -p "$repo/.github/scripts" "$work/bin" "$work/gh"
cp "$SCRIPT" "$repo/.github/scripts/check-upstream-fixes.sh"
git -C "$repo" init -q
cat >"$repo/flake.lock" <<'EOF'
{
  "nodes": {
    "root": { "inputs": { "nixpkgs": "nixpkgs_2", "catppuccin": "catppuccin" } },
    "nixpkgs": { "locked": { "rev": "wrongwrongwrong" } },
    "nixpkgs_2": { "locked": { "rev": "pinrev000000" } },
    "catppuccin": { "locked": { "rev": "catrev000000" } }
  }
}
EOF
manifest="$repo/manifest.json"

BASH_BIN="$(command -v bash)"

# gh api <path> --jq <filter>: answers from $MOCK_GH/<path with / ? = &
# replaced by _>. A file holding __404__ or __502__ fails like gh does; a
# missing file is a 502 too (an unexpected call).
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
[ "$1" = api ] || exit 64
path="$2"
filter=.
[ "${3:-}" = --jq ] && filter="$4"
f="$MOCK_GH/$(tr '/?=&' '____' <<<"$path")"
body="$(cat "$f" 2>/dev/null || echo __502__)"
case "$body" in
__404__) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
__502__) echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1 ;;
esac
jq -r "$filter" <<<"$body"
MOCK
} >"$work/bin/gh"

# nix eval prints $MOCK_NIX_VERSION, or fails when it is empty.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
[ "$1" = eval ] || exit 64
[ -n "${MOCK_NIX_VERSION:-}" ] || { echo "error: attribute missing" >&2; exit 1; }
printf '%s' "$MOCK_NIX_VERSION"
MOCK
} >"$work/bin/nix"
chmod +x "$work/bin/gh" "$work/bin/nix"
export PATH="$work/bin:$PATH" MOCK_GH="$work/gh"

FAIL=0
bad() {
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s\n' "$*" >&2
}

# gh_answer <api path> <body>
gh_answer() {
	printf '%s\n' "$2" >"$MOCK_GH/$(tr '/?=&' '____' <<<"$1")"
}

# manifest_with <entry json>...
manifest_with() {
	jq -n '{fixes: $ARGS.positional}' --jsonargs "$@" >"$manifest"
}

reset() {
	rm -f "$MOCK_GH"/*
	export MOCK_NIX_VERSION=""
}

run() {
	status=0
	(cd "$repo" && bash .github/scripts/check-upstream-fixes.sh manifest.json) \
		>"$work/out" 2>"$work/err" || status=$?
}

# expect <name> <exit status> <resolved ids as a JSON array>
expect() {
	run
	[ "$status" -eq "$2" ] || bad "$1: exit $status, expected $2: $(cat "$work/err")"
	local ids
	ids="$(jq -c '[.[].id]' "$work/out" 2>/dev/null || echo "unparsable: $(cat "$work/out")")"
	[ "$ids" = "$3" ] || bad "$1: resolved $ids, expected $3"
}

rel='{"id": "rel", "repo": "o/r", "check": "release-contains-commit", "fix_commit": "fixfixfix"}'
minv='{"id": "minv", "repo": "o/r", "check": "release-min-version", "min_version": "2.0"}'
iss='{"id": "iss", "repo": "o/r", "check": "issue-closed", "issue": 7}'
pkg='{"id": "pkg", "repo": "NixOS/nixpkgs", "check": "pkgs-min-version", "package": "foo", "eval_host": "h", "min_version": "1.5"}'
pin='{"id": "pin", "repo": "NixOS/nixpkgs", "check": "nixpkgs-pin-contains-commit", "fix_commit": "fixfixfix", "pin_node": "nixpkgs"}'
port='{"id": "port", "repo": "catppuccin/x", "check": "flake-input-port-contains-commit", "fix_commit": "fixfixfix", "pin_node": "catppuccin", "sources_repo": "catppuccin/nix", "sources_path": "pkgs/sources.json", "port": "x"}'
done_entry='{"id": "old", "done": true, "repo": "o/r", "check": "issue-closed", "issue": 1}'

ports_json="$(jq -cn '{x: {rev: "portrev00000"}}' | base64 -w0)"

# Every check type answers normally: rel, iss, pkg, pin and port resolve;
# minv does not. The done entry is never looked up.
all_ok() {
	gh_answer repos/o/r/releases/latest '{"tag_name": "v1.4"}'
	gh_answer repos/o/r/compare/fixfixfix...v1.4 '{"status": "ahead"}'
	gh_answer repos/o/r/issues/7 '{"state": "closed"}'
	export MOCK_NIX_VERSION=1.6
	gh_answer repos/NixOS/nixpkgs/compare/fixfixfix...pinrev000000 '{"status": "identical"}'
	gh_answer "repos/catppuccin/nix/contents/pkgs/sources.json?ref=catrev000000" "{\"content\": \"$ports_json\"}"
	gh_answer repos/catppuccin/x/compare/fixfixfix...portrev00000 '{"status": "ahead"}'
}

reset
all_ok
manifest_with "$rel" "$minv" "$iss" "$pkg" "$pin" "$port" "$done_entry"
expect 'all checked' 0 '["rel","iss","pkg","pin","port"]'

# Legitimate negatives are exit 0, not errors.
reset
all_ok
gh_answer repos/o/r/compare/fixfixfix...v1.4 '{"status": "behind"}'
gh_answer repos/o/r/issues/7 '{"state": "open"}'
export MOCK_NIX_VERSION=1.4
gh_answer repos/NixOS/nixpkgs/compare/fixfixfix...pinrev000000 '{"status": "diverged"}'
manifest_with "$rel" "$iss" "$pkg" "$pin"
expect 'not resolved yet' 0 '[]'

# No releases at all (404) falls back to tags; no tags either is a skip.
reset
gh_answer repos/o/r/releases/latest __404__
gh_answer repos/o/r/tags '[{"name": "v1.4"}]'
gh_answer repos/o/r/compare/fixfixfix...v1.4 '{"status": "ahead"}'
manifest_with "$rel"
expect 'tags fallback' 0 '["rel"]'
gh_answer repos/o/r/tags '[]'
expect 'no releases or tags' 0 '[]'

# A fix not known yet (null fix_commit / min_version) is BLOCKED: no lookup.
reset
manifest_with "$(jq -c '.fix_commit = null' <<<"$pin")" "$(jq -c '.min_version = null' <<<"$minv")"
expect 'blocked' 0 '[]'
grep -q 'BLOCKED: fix_commit' "$work/err" || bad 'blocked: no BLOCKED line for fix_commit'

# The regression: the only open entry's lookup fails. This used to resolve
# nothing with exit 0, and the workflow then closed the sticky issue.
for case in \
	'releases/latest 502|repos/o/r/releases/latest|__502__|rel' \
	'tags 502|repos/o/r/tags|__502__|rel' \
	'compare 502|repos/o/r/compare/fixfixfix...v1.4|__502__|rel' \
	'compare 404|repos/o/r/compare/fixfixfix...v1.4|__404__|rel' \
	'compare odd status|repos/o/r/compare/fixfixfix...v1.4|{"status": "weird"}|rel' \
	'issue 502|repos/o/r/issues/7|__502__|iss' \
	'issue odd state|repos/o/r/issues/7|{"state": null}|iss' \
	'pin compare 502|repos/NixOS/nixpkgs/compare/fixfixfix...pinrev000000|__502__|pin' \
	'sources 502|repos/catppuccin/nix/contents/pkgs/sources.json?ref=catrev000000|__502__|port' \
	'port compare 502|repos/catppuccin/x/compare/fixfixfix...portrev00000|__502__|port'; do
	IFS='|' read -r name path body entry <<<"$case"
	reset
	all_ok
	[ "$name" != 'tags 502' ] || gh_answer repos/o/r/releases/latest __404__
	gh_answer "$path" "$body"
	manifest_with "${!entry}"
	expect "$name" 2 '[]'
	grep -q 'ERROR' "$work/err" || bad "$name: no ERROR line"
done

# A failed eval is an error, not "version too old".
reset
manifest_with "$pkg"
expect 'nix eval fails' 2 '[]'

# A port missing from the input's sources file is an error.
reset
all_ok
gh_answer "repos/catppuccin/nix/contents/pkgs/sources.json?ref=catrev000000" \
	"{\"content\": \"$(jq -cn '{y: {rev: "r"}}' | base64 -w0)\"}"
manifest_with "$port"
expect 'port missing' 2 '[]'

# A pin_node with no root input in flake.lock is an error.
reset
manifest_with "$(jq -c '.pin_node = "nixpkgs-nope"' <<<"$pin")"
expect 'unknown pin_node' 2 '[]'

# One failure does not hide the other entries: they are still checked and
# printed, but the run still fails.
reset
all_ok
gh_answer repos/o/r/issues/7 __502__
manifest_with "$rel" "$iss" "$pin"
expect 'partial failure' 2 '["rel","pin"]'

# An unreadable manifest is a hard error, never "nothing open".
reset
echo '{"fixes": [' >"$manifest"
run
[ "$status" -ne 0 ] && [ "$status" -ne 2 ] || bad "bad manifest: exit $status, expected 1"
[ ! -s "$work/out" ] || bad "bad manifest: printed $(cat "$work/out")"

if [ "$FAIL" -ne 0 ]; then
	echo "check-upstream-fixes-test: $FAIL failure(s)" >&2
	exit 1
fi
echo "check-upstream-fixes-test: all cases passed"
