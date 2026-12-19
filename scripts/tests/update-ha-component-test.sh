#!/usr/bin/env bash
#
# update-ha-component-test.sh -- hermetic tests for
# scripts/update-ha-component.sh, the updater update-ha-components.yaml runs
# daily, using a mock curl (the GitHub releases API) and a mock nix (the two
# prefetchers).
#
# No network, no Nix daemon: runs as a flake check
# (`.#checks.<system>.update-ha-component`) and as a pre-commit hook.
#
# Usage: bash scripts/tests/update-ha-component-test.sh   (from the repo root)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/update-ha-component.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The script finds the pin relative to its own location, so it runs from a
# copy inside a scratch repo.
repo="$work/repo"
pin="$repo/hosts/linux/corehub/home-automation/demo/pin.json"
mkdir -p "$repo/scripts" "$(dirname "$pin")" "$work/bin"
cp "$SCRIPT" "$repo/scripts/update-ha-component.sh"

NEW_HASH='sha256-NEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEWNEW0='
RELEASE="$work/release.json"
NIX_LOG="$work/nix.log"
export NEW_HASH RELEASE NIX_LOG

# Mocks get bash's absolute path: the flake-check sandbox has no
# /usr/bin/env.
BASH_BIN="$(command -v bash)"

# curl: the only call is .../releases/latest, answered from $RELEASE.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
for a in "$@"; do
	case "$a" in
	https://api.github.com/repos/*/releases/latest) cat "$RELEASE"; exit 0 ;;
	esac
done
exit 22
MOCK
} >"$work/bin/curl"

# nix: records each invocation, fails when MOCK_NIX_FAIL is set, and
# otherwise answers either prefetcher with $NEW_HASH.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
echo "$*" >>"$NIX_LOG"
[ -z "${MOCK_NIX_FAIL:-}" ] || exit 1
case "$1 $2" in
"flake prefetch" | "store prefetch-file") printf '{"hash": "%s"}\n' "$NEW_HASH" ;;
*) exit 1 ;;
esac
MOCK
} >"$work/bin/nix"
chmod +x "$work/bin/curl" "$work/bin/nix"

export PATH="$work/bin:$PATH"
unset GH_TOKEN

fail=0
pass() { echo "ok   $*"; }
bad() {
	echo "FAIL $*"
	fail=1
}

release() { # tag [asset names...]
	local tag="$1"
	shift
	jq -n --arg tag "$tag" '{tag_name: $tag, assets: ($ARGS.positional | map({name: .}))}' \
		--args "$@" >"$RELEASE"
}

pin_with() { # version [asset]
	if [ -n "${2:-}" ]; then
		jq -n --arg v "$1" --arg a "$2" '{repo: "owner/demo", version: $v, asset: $a, hash: "sha256-OLD"}' >"$pin"
	else
		jq -n --arg v "$1" '{repo: "owner/demo", version: $v, hash: "sha256-OLD"}' >"$pin"
	fi
}

run() {
	rm -f "$NIX_LOG"
	set +e
	bash "$repo/scripts/update-ha-component.sh" demo >"$work/out" 2>&1
	rc=$?
	set -e
}

nix_calls() { if [ -f "$NIX_LOG" ]; then cat "$NIX_LOG"; fi; }

# --- 1. already current: exit 0, nothing written, nothing fetched ---------
pin_with 1.0 demo.zip
release v1.0 demo.zip
before="$(cat "$pin")"
run
if [ "$rc" = 0 ]; then pass "current: exit 0"; else bad "current: exit $rc ($(cat "$work/out"))"; fi
if [ "$(cat "$pin")" = "$before" ]; then pass "current: pin untouched"; else bad "current: pin changed"; fi
if [ -z "$(nix_calls)" ]; then pass "current: nothing prefetched"; else bad "current: prefetched $(nix_calls)"; fi

# --- 2. tag pin: prefetches the tag, writes no asset field ----------------
pin_with 1.0
release v1.1
run
if [ "$rc" = 2 ]; then pass "tag pin: exit 2"; else bad "tag pin: exit $rc ($(cat "$work/out"))"; fi
if [ "$(nix_calls)" = "flake prefetch --json github:owner/demo/v1.1" ]; then pass "tag pin: prefetched the tag"; else bad "tag pin: nix called with: $(nix_calls)"; fi
if [ "$(jq -c . "$pin")" = "{\"repo\":\"owner/demo\",\"version\":\"1.1\",\"hash\":\"$NEW_HASH\"}" ]; then pass "tag pin: pin rewritten without asset"; else bad "tag pin: pin is $(jq -c . "$pin")"; fi

# --- 3. asset pin: prefetches the asset unpacked, keeps the field ---------
pin_with 1.0 demo.zip
release v1.1 other.tar.gz demo.zip
run
if [ "$rc" = 2 ]; then pass "asset pin: exit 2"; else bad "asset pin: exit $rc ($(cat "$work/out"))"; fi
if [ "$(nix_calls)" = "store prefetch-file --unpack --json https://github.com/owner/demo/releases/download/v1.1/demo.zip" ]; then pass "asset pin: prefetched the asset unpacked"; else bad "asset pin: nix called with: $(nix_calls)"; fi
if [ "$(jq -c . "$pin")" = "{\"repo\":\"owner/demo\",\"version\":\"1.1\",\"asset\":\"demo.zip\",\"hash\":\"$NEW_HASH\"}" ]; then pass "asset pin: pin keeps asset, in field order"; else bad "asset pin: pin is $(jq -c . "$pin")"; fi

# --- 4. a tag without "v": the URL is the one custom-component.nix builds --
pin_with 1.0 demo.zip
release 1.2 demo.zip
run
if [[ "$(nix_calls)" == *"/releases/download/v1.2/demo.zip" ]]; then pass "unprefixed tag: prefetch URL uses v<version>"; else bad "unprefixed tag: nix called with: $(nix_calls)"; fi

# --- 5. failures: exit 1 and leave the pin alone --------------------------
expect_failure() { # label expected-message nix-calls-allowed(yes|no)
	if [ "$rc" = 1 ]; then pass "$1: exit 1"; else bad "$1: exit $rc"; fi
	if [ "$(cat "$pin")" = "$before" ]; then pass "$1: pin untouched"; else bad "$1: pin changed to $(jq -c . "$pin")"; fi
	if grep -qF "$2" "$work/out"; then pass "$1: says '$2'"; else bad "$1: output was $(cat "$work/out")"; fi
	if [ "$3" = no ] && [ -n "$(nix_calls)" ]; then bad "$1: prefetched $(nix_calls)"; fi
}

pin_with 1.0 demo.zip
release v1.1 other.zip
before="$(cat "$pin")"
run
expect_failure "asset missing from release" "has no asset named demo.zip" no

pin_with 1.0 '../evil.zip'
release v1.1 '../evil.zip'
before="$(cat "$pin")"
run
expect_failure "invalid asset name" "unexpected asset" no

pin_with 1.0 demo.zip
release v1.1 demo.zip
before="$(cat "$pin")"
MOCK_NIX_FAIL=1 run
expect_failure "asset prefetch fails" "could not prefetch https://github.com/owner/demo/releases/download/v1.1/demo.zip" yes

pin_with 1.0
release v1.1
before="$(cat "$pin")"
MOCK_NIX_FAIL=1 run
expect_failure "tag prefetch fails" "could not prefetch tag v1.1" yes

pin_with 1.0 demo.zip
release 'v1.1-beta' demo.zip
before="$(cat "$pin")"
run
expect_failure "non-numeric tag" "unexpected release tag" no

exit "$fail"
