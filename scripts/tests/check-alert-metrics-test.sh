#!/usr/bin/env bash
#
# check-alert-metrics-test.sh -- hermetic tests for
# scripts/check-alert-metrics.sh, with a mock Prometheus (curl) and a scratch
# git repository holding a base commit and a "pull request" commit on top.
#
# What must hold: a metric a PR adds together with its producer passes as
# PENDING; a new metric with no producer in the PR (a typo), a metric the
# base's rules already used, and anything checked without BASE_REF still
# fail; a missing tool or an unreachable Prometheus fails rather than skips.
#
# No network, no Nix daemon: runs as a flake check
# (`.#checks.<system>.check-alert-metrics`) and as a pre-commit hook.
#
# Usage: bash scripts/tests/check-alert-metrics-test.sh   (from the repo root)

set -euo pipefail

# Run as a pre-commit hook, git exports GIT_INDEX_FILE and friends for the
# outer repository; the scratch repository below must not inherit them.
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX GIT_OBJECT_DIRECTORY GIT_COMMON_DIR

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/check-alert-metrics.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" GIT_CONFIG_GLOBAL="$work/gitconfig"
mkdir -p "$HOME" "$work/bin" "$work/series"
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main

BASH_BIN="$(command -v bash)"

# curl: the reachability probe succeeds unless MOCK_DOWN=1; a count() query
# answers with $MOCK_SERIES/<metric> (the series count), or no result.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
query=""
for a in "$@"; do
	case "$a" in
	*/api/v1/status/buildinfo) [ "${MOCK_DOWN:-0}" = 1 ] && exit 7; echo '{"status":"success"}'; exit 0 ;;
	query=count\(*\)) query="${a#query=count(}"; query="${query%)}" ;;
	esac
done
if [ -n "$query" ] && [ -f "$MOCK_SERIES/$query" ]; then
	printf '{"status":"success","data":{"result":[{"value":[0,"%s"]}]}}' "$(cat "$MOCK_SERIES/$query")"
else
	echo '{"status":"success","data":{"result":[]}}'
fi
MOCK
} >"$work/bin/curl"
chmod +x "$work/bin/curl"
export PATH="$work/bin:$PATH" MOCK_SERIES="$work/series"

FAIL=0
bad() {
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s\n' "$*" >&2
}

repo="$work/repo"
rules="modules/monitoring/master/alert-rules"

rule() {
	printf '  - name: %s\n    rules:\n      - alert: %s\n        expr: %s > 0\n' "$1" "$1" "$2"
}

# The base: one rule, on a metric Prometheus has.
git init -q "$repo"
mkdir -p "$repo/scripts" "$repo/$rules/tests" "$repo/modules/collector"
cp "$SCRIPT" "$repo/scripts/check-alert-metrics.sh"
{
	echo 'groups:'
	rule Old old_metric_total
} >"$repo/$rules/base.yaml"
echo 'echo old_metric_total 1' >"$repo/modules/collector/old.sh"
git -C "$repo" add -A
git -C "$repo" commit -q -m base
BASE="$(git -C "$repo" rev-parse HEAD)"
echo 3 >"$work/series/old_metric_total"

# pr <name>: a branch off the base; the caller changes files, then commit.
pr() {
	git -C "$repo" checkout -q -B "$1" "$BASE"
}
commit() {
	git -C "$repo" add -A
	git -C "$repo" commit -q -m change
}

run() {
	status=0
	(cd "$repo" && env "$@" bash scripts/check-alert-metrics.sh http://prom.invalid) >"$work/out" 2>&1 || status=$?
}

expect() { # <name> <status> <grep pattern>
	[ "$status" -eq "$2" ] || bad "$1: exit $status, expected $2: $(cat "$work/out")"
	grep -q -- "$3" "$work/out" || bad "$1: output lacks '$3': $(cat "$work/out")"
}

# A new rule and the collector that produces its metric, in one PR.
pr new-with-producer
rule New new_metric_seconds >>"$repo/$rules/base.yaml"
echo 'echo new_metric_seconds 1' >"$repo/modules/collector/new.sh"
commit
run BASE_REF="$BASE"
expect 'new with producer' 0 'PENDING  new_metric_seconds'
grep -q 'except 1 added by this change' "$work/out" || bad 'new with producer: summary does not mention the pending metric'

# The same change checked without a base (workflow_dispatch): strict.
run BASE_REF=
expect 'no base' 1 'MISSING  new_metric_seconds'

# A new rule whose metric nothing in the PR produces: a typo, still fails.
pr typo
rule Typo new_metric_secnods >>"$repo/$rules/base.yaml"
echo 'echo new_metric_seconds 1' >"$repo/modules/collector/new.sh"
commit
run BASE_REF="$BASE"
expect 'typo' 1 'MISSING  new_metric_secnods'

# The name appearing only under alert-rules (e.g. in a rule test) is not a
# producer.
pr only-in-rule-tests
rule New new_metric_seconds >>"$repo/$rules/base.yaml"
echo "series: 'new_metric_seconds{}'" >"$repo/$rules/tests/new-test.yaml"
commit
run BASE_REF="$BASE"
expect 'producer only in rule tests' 1 'MISSING  new_metric_seconds'

# A metric the base's rules already used is never pending, even if the PR
# touches its producer: it is genuinely missing.
pr existing-goes-missing
echo 'echo old_metric_total 2' >"$repo/modules/collector/old.sh"
commit
rm "$work/series/old_metric_total"
run BASE_REF="$BASE"
expect 'existing metric missing' 1 'MISSING  old_metric_total'
echo 3 >"$work/series/old_metric_total"

# A clean PR passes as before.
pr unrelated
echo '# docs' >"$repo/README"
commit
run BASE_REF="$BASE"
expect 'clean' 0 'All referenced metrics resolve.'

# A base that is not in the checkout is an error, not a silent strict run.
run BASE_REF=0123456789abcdef0123456789abcdef01234567
expect 'unknown base' 1 'is not a commit in this checkout'

# Unreachable Prometheus and missing tools fail; they never skip.
run BASE_REF="$BASE" MOCK_DOWN=1
expect 'unreachable' 1 'the rules were NOT checked'
# A PATH of exactly what the checker needs to start (bash, dirname), never
# whole host directories that might also hold the real curl.
mkdir -p "$work/minimal-bin"
for tool in bash dirname; do
	ln -sf "$(command -v "$tool")" "$work/minimal-bin/$tool"
done
run PATH="$work/minimal-bin"
expect 'no curl' 1 'curl is not on PATH'

if [ "$FAIL" -ne 0 ]; then
	echo "check-alert-metrics-test: $FAIL failure(s)" >&2
	exit 1
fi
echo "check-alert-metrics-test: all cases passed"
