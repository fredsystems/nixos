#!/usr/bin/env bash
#
# update-g5a-test.sh -- hermetic tests for scripts/update-g5a.sh, the
# updater update-g5a.yaml runs daily, using a mock curl and nix.
#
# No network, no Nix daemon: runs as a flake check
# (`.#checks.<system>.update-g5a`) and as a pre-commit hook.
#
# Usage: bash scripts/tests/update-g5a-test.sh   (from the repo root)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/update-g5a.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# update-g5a.sh finds its pin relative to its own location, so each case runs
# a copy inside a scratch repo.
repo="$work/repo"
mkdir -p "$repo/scripts" "$repo/overlays" "$work/bin"
cp "$SCRIPT" "$repo/scripts/update-g5a.sh"
pin="$repo/overlays/g5a.json"

SRC_HASH='sha256-SRCSRCSRCSRCSRCSRCSRCSRCSRCSRCSRCSRCSRCSRC0='
VENDOR_HASH='sha256-VENDORVENDORVENDORVENDORVENDORVENDORVENDOR0='

# Mocks get bash's absolute path: the flake-check sandbox has no
# /usr/bin/env.
BASH_BIN="$(command -v bash)"

# curl prints $MOCK_TAG as the latest release, or fails when it is empty.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
[ -n "${MOCK_TAG:-}" ] || exit 22
printf '{"tag_name": "%s"}\n' "$MOCK_TAG"
MOCK
} >"$work/bin/curl"

# nix: `flake prefetch` returns $SRC_HASH; `build` records the pin it saw
# and then behaves per $MOCK_BUILD.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
case "$1" in
flake) printf '{"hash": "%s"}\n' "$SRC_HASH" ;;
build)
	cp "$PIN" "$MOCK_SEEN_PIN"
	case "$MOCK_BUILD" in
	mismatch)
		echo "error: hash mismatch in fixed-output derivation 'g5a-go-modules.drv':" >&2
		echo "         specified: sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" >&2
		echo "            got:    $VENDOR_HASH" >&2
		exit 1
		;;
	other)
		echo "error: some unrelated evaluation failure" >&2
		exit 1
		;;
	hang)
		# Stand in for a long build; the test signals the updater meanwhile.
		echo "$$" >"$MOCK_BUILDING"
		exec sleep 30
		;;
	esac
	;;
*) exit 64 ;;
esac
MOCK
} >"$work/bin/nix"
chmod +x "$work/bin/curl" "$work/bin/nix"

export PATH="$work/bin:$PATH" PIN="$pin" SRC_HASH VENDOR_HASH
export MOCK_SEEN_PIN="$work/seen-pin" MOCK_BUILDING="$work/building"

FAIL=0
bad() {
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s\n' "$*" >&2
}

write_pin() {
	jq -n --arg v "$1" --arg h "$2" --arg vh "$3" \
		'{version: $v, hash: $h, vendorHash: $vh}' >"$pin"
}

run() {
	status=0
	bash "$repo/scripts/update-g5a.sh" >"$work/out" 2>&1 || status=$?
}

OLD_PIN_ARGS=(0.1.24 sha256-OLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLDOLD0= sha256-OLDVENDOROLDVENDOROLDVENDOROLDVENDOROLDVEN0=)

# Already current: exit 0, pin untouched, nothing built.
write_pin 0.1.25 "$SRC_HASH" "$VENDOR_HASH"
cp "$pin" "$work/before"
rm -f "$MOCK_SEEN_PIN"
MOCK_TAG=g5a-v0.1.25 MOCK_BUILD=mismatch run
[ "$status" -eq 0 ] || bad "current: exit $status, expected 0"
cmp -s "$pin" "$work/before" || bad 'current: pin was modified'
[ ! -e "$MOCK_SEEN_PIN" ] || bad 'current: nix build ran'

# New release: exit 2 and a complete pin. The build saw the provisional
# empty vendorHash.
write_pin "${OLD_PIN_ARGS[@]}"
MOCK_TAG=g5a-v0.1.25 MOCK_BUILD=mismatch run
[ "$status" -eq 2 ] || bad "update: exit $status, expected 2"
[ "$(jq -r .version "$pin")" = 0.1.25 ] || bad "update: version is $(jq -r .version "$pin")"
[ "$(jq -r .hash "$pin")" = "$SRC_HASH" ] || bad "update: hash is $(jq -r .hash "$pin")"
[ "$(jq -r .vendorHash "$pin")" = "$VENDOR_HASH" ] || bad "update: vendorHash is $(jq -r .vendorHash "$pin")"
[ "$(jq -r .vendorHash "$MOCK_SEEN_PIN")" = "" ] || bad 'update: build did not see an empty vendorHash'

# A malformed tag is refused before anything is written.
write_pin "${OLD_PIN_ARGS[@]}"
cp "$pin" "$work/before"
MOCK_TAG='g5a-v0.1.25;rm -rf /' MOCK_BUILD=mismatch run
[ "$status" -eq 1 ] || bad "bad tag: exit $status, expected 1"
cmp -s "$pin" "$work/before" || bad 'bad tag: pin was modified'

# An unreachable releases API fails without touching the pin.
MOCK_TAG='' MOCK_BUILD=mismatch run
[ "$status" -eq 1 ] || bad "no api: exit $status, expected 1"
cmp -s "$pin" "$work/before" || bad 'no api: pin was modified'

# A build that fails without reporting a hash restores the original pin.
MOCK_TAG=g5a-v0.1.25 MOCK_BUILD=other run
[ "$status" -eq 1 ] || bad "no hash: exit $status, expected 1"
cmp -s "$pin" "$work/before" || bad 'no hash: pin was not restored'

# A run signalled mid-build (a cancelled CI job) restores the original pin.
rm -f "$MOCK_BUILDING"
MOCK_TAG=g5a-v0.1.25 MOCK_BUILD=hang bash "$repo/scripts/update-g5a.sh" >"$work/out" 2>&1 &
updater=$!
for _ in $(seq 100); do
	[ -s "$MOCK_BUILDING" ] && break
	sleep 0.1
done
if [ -s "$MOCK_BUILDING" ]; then
	[ "$(jq -r .vendorHash "$pin")" = "" ] || bad 'signalled: provisional pin not written before the build'
	kill -TERM "$updater"
	# Bash runs the trap only once the foreground build returns; end it.
	kill -TERM "$(cat "$MOCK_BUILDING")" 2>/dev/null || true
	status=0
	wait "$updater" || status=$?
	[ "$status" -ne 0 ] && [ "$status" -ne 2 ] || bad "signalled: exit $status, expected an error"
	cmp -s "$pin" "$work/before" || bad 'signalled: pin was not restored'
else
	kill "$updater" 2>/dev/null || true
	bad 'signalled: the mock build never started'
fi

# A provisional pin left behind (latest version, empty vendorHash) is not
# "already up to date": the next run completes it.
write_pin 0.1.25 "$SRC_HASH" ""
MOCK_TAG=g5a-v0.1.25 MOCK_BUILD=mismatch run
[ "$status" -eq 2 ] || bad "provisional: exit $status, expected 2"
[ "$(jq -r .vendorHash "$pin")" = "$VENDOR_HASH" ] || bad 'provisional: vendorHash not recovered'

if [ "$FAIL" -ne 0 ]; then
	echo "update-g5a-test: $FAIL failure(s)" >&2
	exit 1
fi
echo "update-g5a-test: all cases passed"
