#!/usr/bin/env bash
#
# update-ha-component-test.sh -- hermetic tests for
# scripts/update-ha-component.sh, the updater update-ha-components.yaml runs
# daily, using a mock curl (the GitHub releases and commits APIs, and PyPI) and a mock
# nix (the two prefetchers and the hash converter), whose unpacked source is a real scratch
# directory so the manifest.json the script reads is a real file.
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
REQ_HASH='sha256-REQREQREQREQREQREQREQREQREQREQREQREQREQREQ0='
REQ_SHA='a6dbc72fd9d358757955f4c7289f51dd38ae10b8'
RELEASE="$work/release.json"
NIX_LOG="$work/nix.log"
# What the mock prefetchers hand back as the unpacked source. A real
# directory, so the script reads a real manifest.json out of it; each test
# writes the manifest it wants with manifest_with / manifest_at.
SRC="$work/src"
# The sdist digest the mock PyPI serves, and what the mock nix converts it to.
PYPI_SHA='6dde0fddd6d2d8c13dee340262bbff1e8a8c4f5055da8d73279162083165c6e0'
PYPI_HASH='sha256-PYPIPYPIPYPIPYPIPYPIPYPIPYPIPYPIPYPIPYPIPY0='
CURL_LOG="$work/curl.log"
export PYPI_SHA PYPI_HASH CURL_LOG
export NEW_HASH REQ_HASH REQ_SHA RELEASE NIX_LOG SRC

# Mocks get bash's absolute path: the flake-check sandbox has no
# /usr/bin/env.
BASH_BIN="$(command -v bash)"

# curl: .../releases/latest is answered from $RELEASE, and
# .../commits/<ref> resolves a requirement's commit to $REQ_SHA, dated
# 2026-12-23. MOCK_CURL_COMMIT_FAIL fails only the commit lookup.
# pypi.org/pypi/<name>/<version>/json lists a wheel and an sdist;
# MOCK_PYPI_FAIL fails it, MOCK_PYPI_NO_SDIST leaves only the wheel.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
echo "$*" >>"$CURL_LOG"
for a in "$@"; do
	case "$a" in
	https://pypi.org/pypi/*/*/json)
		[ -z "${MOCK_PYPI_FAIL:-}" ] || exit 22
		p="${a#https://pypi.org/pypi/}"
		p="${p%/json}"
		jq -n --arg f "${p%/*}-${p#*/}" --arg sha "$PYPI_SHA" --arg nosdist "${MOCK_PYPI_NO_SDIST:-}" \
			'{urls: ([{packagetype: "bdist_wheel", filename: "\($f)-py3-none-any.whl", digests: {sha256: "wheel"}}]
			  + (if $nosdist == "" then [{packagetype: "sdist", filename: "\($f).tar.gz", digests: {sha256: $sha}}] else [] end))}'
		exit 0
		;;
	https://api.github.com/repos/*/releases/latest) cat "$RELEASE"; exit 0 ;;
	https://api.github.com/repos/*/commits/*)
		[ -z "${MOCK_CURL_COMMIT_FAIL:-}" ] || exit 22
		printf '{"sha": "%s", "commit": {"committer": {"date": "2026-12-23T06:14:06Z"}}}\n' "$REQ_SHA"
		exit 0
		;;
	esac
done
exit 22
MOCK
} >"$work/bin/curl"

# nix: records each invocation, fails when MOCK_NIX_FAIL is set, and
# otherwise answers either prefetcher with a hash and $SRC as the unpacked
# source. A requirement's commit prefetch (github:<owner>/<repo>/<40 hex>)
# answers $REQ_HASH, so the pin can be told the two apart.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
echo "$*" >>"$NIX_LOG"
[ -z "${MOCK_NIX_FAIL:-}" ] || exit 1
case "$1 $2" in
"hash convert")
	[ "$*" = "hash convert --hash-algo sha256 --to sri $PYPI_SHA" ] || exit 1
	echo "$PYPI_HASH"
	;;
"flake prefetch" | "store prefetch-file")
	case "$*" in
	*/[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f])
		printf '{"hash": "%s", "storePath": "%s"}\n' "$REQ_HASH" "$SRC" ;;
	*) printf '{"hash": "%s", "storePath": "%s"}\n' "$NEW_HASH" "$SRC" ;;
	esac
	;;
*) exit 1 ;;
esac
MOCK
} >"$work/bin/nix"
chmod +x "$work/bin/curl" "$work/bin/nix"

# The manifest the mock source carries, at the asset shape (root) or the tag
# shape (custom_components/demo/).
manifest_with() { # [requirement...]
	rm -rf "$SRC"
	mkdir -p "$SRC"
	jq -n '{domain: "demo", requirements: $ARGS.positional}' --args "$@" >"$SRC/manifest.json"
}

manifest_at_tag_shape() { # requirements-json
	rm -rf "$SRC"
	mkdir -p "$SRC/custom_components/demo"
	jq -n --argjson r "$1" '{domain: "demo", requirements: $r}' \
		>"$SRC/custom_components/demo/manifest.json"
}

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

pin_with() { # version [asset] [old-requirements-json]
	if [ -n "${2:-}" ]; then
		jq -n --arg v "$1" --arg a "$2" --argjson r "${3:-[]}" \
			'{repo: "owner/demo", version: $v, asset: $a, hash: "sha256-OLD", requirements: $r}' >"$pin"
	else
		jq -n --arg v "$1" --argjson r "${3:-[]}" \
			'{repo: "owner/demo", version: $v, hash: "sha256-OLD", requirements: $r}' >"$pin"
	fi
}

pin_with_prefix() { # version prefix [asset]
	jq -n --arg v "$1" --arg p "$2" --arg a "${3:-}" \
		'{repo: "owner/demo", version: $v, tagPrefix: $p}
		 + (if $a == "" then {} else {asset: $a} end)
		 + {hash: "sha256-OLD", requirements: []}' >"$pin"
}

# The requirement every git-resolution test uses, abbreviated as myq 0.2.29's
# manifest abbreviated it, so the full-sha resolution is exercised.
GIT_REQ='myqcloud@git+https://github.com/bvdcode/myqcloud.git@a6dbc72'

run() {
	rm -f "$NIX_LOG" "$CURL_LOG"
	set +e
	bash "$repo/scripts/update-ha-component.sh" demo >"$work/out" 2>&1
	rc=$?
	set -e
}

nix_calls() { if [ -f "$NIX_LOG" ]; then cat "$NIX_LOG"; fi; }

# --- 1. already current: exit 0, nothing written, nothing fetched ---------
pin_with 1.0 demo.zip
release v1.0 demo.zip
manifest_with
before="$(cat "$pin")"
run
if [ "$rc" = 0 ]; then pass "current: exit 0"; else bad "current: exit $rc ($(cat "$work/out"))"; fi
if [ "$(cat "$pin")" = "$before" ]; then pass "current: pin untouched"; else bad "current: pin changed"; fi
if [ -z "$(nix_calls)" ]; then pass "current: nothing prefetched"; else bad "current: prefetched $(nix_calls)"; fi

# --- 2. tag pin: prefetches the tag, writes no asset field ----------------
pin_with 1.0
release v1.1
# A tag's source keeps its manifest under custom_components/<domain>/, so
# this also proves the requirements are found at that shape, not just at an
# asset's root.
manifest_at_tag_shape '["dep==1.0"]'
run
if [ "$rc" = 2 ]; then pass "tag pin: exit 2"; else bad "tag pin: exit $rc ($(cat "$work/out"))"; fi
if [ "$(nix_calls)" = "flake prefetch --json github:owner/demo/v1.1" ]; then pass "tag pin: prefetched the tag"; else bad "tag pin: nix called with: $(nix_calls)"; fi
if [ "$(jq -c . "$pin")" = "{\"repo\":\"owner/demo\",\"version\":\"1.1\",\"hash\":\"$NEW_HASH\",\"requirements\":[\"dep==1.0\"]}" ]; then pass "tag pin: pin rewritten without asset, requirements from the nested manifest"; else bad "tag pin: pin is $(jq -c . "$pin")"; fi

# --- 3. asset pin: prefetches the asset unpacked, keeps the field ---------
pin_with 1.0 demo.zip
release v1.1 other.tar.gz demo.zip
manifest_with
run
if [ "$rc" = 2 ]; then pass "asset pin: exit 2"; else bad "asset pin: exit $rc ($(cat "$work/out"))"; fi
if [ "$(nix_calls)" = "store prefetch-file --unpack --json https://github.com/owner/demo/releases/download/v1.1/demo.zip" ]; then pass "asset pin: prefetched the asset unpacked"; else bad "asset pin: nix called with: $(nix_calls)"; fi
if [ "$(jq -c . "$pin")" = "{\"repo\":\"owner/demo\",\"version\":\"1.1\",\"asset\":\"demo.zip\",\"hash\":\"$NEW_HASH\",\"requirements\":[]}" ]; then pass "asset pin: pin keeps asset, in field order"; else bad "asset pin: pin is $(jq -c . "$pin")"; fi

# --- 4. a tag without "v": the URL is the one custom-component.nix builds --
pin_with 1.0 demo.zip
release 1.2 demo.zip
manifest_with
run
if [[ "$(nix_calls)" == *"/releases/download/v1.2/demo.zip" ]]; then pass "unprefixed tag: prefetch URL uses v<version>"; else bad "unprefixed tag: nix called with: $(nix_calls)"; fi

# --- 4a. the manifest's requirements are recorded verbatim ----------------
pin_with 1.0 demo.zip
release v1.1 demo.zip
manifest_with 'tendcam==1.0.0' 'firebase-messaging==0.4.5'
run
if [ "$(jq -c .requirements "$pin")" = '["tendcam==1.0.0","firebase-messaging==0.4.5"]' ]; then pass "requirements: recorded verbatim, in manifest order"; else bad "requirements: pin has $(jq -c .requirements "$pin")"; fi
if [ "$(jq -r 'has("gitRequirements")' "$pin")" = false ]; then pass "requirements: no gitRequirements when none are git"; else bad "requirements: pin has $(jq -c .gitRequirements "$pin")"; fi

# --- 4b. a git requirement is resolved: full sha, hash, date --------------
pin_with 1.0 demo.zip
release v1.1 demo.zip
manifest_with "$GIT_REQ" 'tendcam==1.0.0'
run
if [ "$rc" = 2 ]; then pass "git requirement: exit 2"; else bad "git requirement: exit $rc ($(cat "$work/out"))"; fi
expected="{\"owner\":\"bvdcode\",\"repo\":\"myqcloud\",\"rev\":\"$REQ_SHA\",\"hash\":\"$REQ_HASH\",\"date\":\"2026-12-23\"}"
if [ "$(jq -c .gitRequirements.myqcloud "$pin")" = "$expected" ]; then pass "git requirement: resolved into gitRequirements"; else bad "git requirement: pin has $(jq -c .gitRequirements.myqcloud "$pin")"; fi
if grep -qF "flake prefetch --json github:bvdcode/myqcloud/$REQ_SHA" "$NIX_LOG"; then pass "git requirement: prefetched the full commit, not the abbreviation"; else bad "git requirement: nix called with: $(nix_calls)"; fi
if [ "$(jq -r '.requirements[0]' "$pin")" = "$GIT_REQ" ]; then pass "git requirement: requirement text kept verbatim"; else bad "git requirement: requirements are $(jq -c .requirements "$pin")"; fi

# --- 4c. a .git-less URL resolves the same way ----------------------------
pin_with 1.0 demo.zip
release v1.1 demo.zip
manifest_with "myqcloud@git+https://github.com/bvdcode/myqcloud@a6dbc72"
run
if [ "$(jq -r .gitRequirements.myqcloud.repo "$pin")" = myqcloud ]; then pass "git requirement: URL without .git resolves"; else bad "git requirement: pin has $(jq -c '.gitRequirements // "none"' "$pin") ($(cat "$work/out"))"; fi

# --- 4d. requirement changes are reported for the PR body -----------------
pin_with 1.0 demo.zip '["tendcam==1.0.0","gone==1.0"]'
release v1.1 demo.zip
manifest_with 'tendcam==1.1.0' 'brand-new==2.0' "$GIT_REQ"
run
report="$(sed -n 's/^requirement-change: //p' "$work/out")"
if grep -qxF 'tendcam==1.0.0 -> tendcam==1.1.0' <<<"$report"; then pass "report: a moved version pin"; else bad "report: $report"; fi
if grep -qxF 'added brand-new==2.0' <<<"$report"; then pass "report: an added requirement"; else bad "report: $report"; fi
if grep -qxF 'removed gone==1.0' <<<"$report"; then pass "report: a removed requirement"; else bad "report: $report"; fi
# A git requirement appearing for the first time is reported even though it
# is resolved: nothing in this repo packages it yet, which is exactly how myq
# 0.2.28 broke.
if grep -qxF "added $GIT_REQ" <<<"$report"; then pass "report: a newly added git requirement"; else bad "report: $report"; fi

# --- 4f. a git requirement that only moves commit is not reported ---------
pin_with 1.0 demo.zip "[\"myqcloud@git+https://github.com/bvdcode/myqcloud.git@0000000\"]"
release v1.1 demo.zip
manifest_with "$GIT_REQ"
run
if [ -z "$(sed -n 's/^requirement-change: //p' "$work/out")" ]; then pass "report: silent when a git requirement only moves commit"; else bad "report: $(sed -n 's/^requirement-change: //p' "$work/out")"; fi
if [ "$(jq -r .gitRequirements.myqcloud.rev "$pin")" = "$REQ_SHA" ]; then pass "report: the moved commit is resolved into the pin regardless"; else bad "report: pin has $(jq -c .gitRequirements "$pin")"; fi

# --- 4e. an unchanged requirement set reports nothing ---------------------
pin_with 1.0 demo.zip '["tendcam==1.0.0"]'
release v1.1 demo.zip
manifest_with 'tendcam==1.0.0'
run
if [ -z "$(sed -n 's/^requirement-change: //p' "$work/out")" ]; then pass "report: nothing when the requirements are unchanged"; else bad "report: $(sed -n 's/^requirement-change: //p' "$work/out")"; fi

# --- 4g. a listed PyPI package is resolved, an unlisted one is not --------
pin_with_pypi() { # pypiRequirements-json [old-requirements-json]
	pin_with 1.0 demo.zip "${2:-[]}"
	jq --argjson p "$1" '. + {pypiRequirements: $p}' "$pin" >"$pin.tmp"
	mv "$pin.tmp" "$pin"
}
pin_with_pypi '{"tendcam": {"version": "1.0.0", "hash": "sha256-OLD"}}' '["tendcam==1.0.0"]'
release v1.1 demo.zip
manifest_with 'tendcam==1.0.1' 'firebase-messaging==0.4.5'
GH_TOKEN=secret run
if [ "$rc" = 2 ]; then pass "pypi: exit 2"; else bad "pypi: exit $rc ($(cat "$work/out"))"; fi
expected="{\"repo\":\"owner/demo\",\"version\":\"1.1\",\"asset\":\"demo.zip\",\"hash\":\"$NEW_HASH\",\"requirements\":[\"tendcam==1.0.1\",\"firebase-messaging==0.4.5\"],\"pypiRequirements\":{\"tendcam\":{\"version\":\"1.0.1\",\"hash\":\"$PYPI_HASH\"}}}"
if [ "$(jq -c . "$pin")" = "$expected" ]; then pass "pypi: only the listed package resolved"; else bad "pypi: pin is $(jq -c . "$pin")"; fi
if grep -qxF 'requirement-change: tendcam==1.0.0 -> tendcam==1.0.1' "$work/out"; then pass "pypi: the move is still reported"; else bad "pypi: output was $(cat "$work/out")"; fi
if grep -F 'api.github.com' "$CURL_LOG" | grep -qF secret && ! grep -F 'pypi.org' "$CURL_LOG" | grep -qF secret; then pass "pypi: the GitHub token goes to GitHub only"; else bad "pypi: curl called with: $(cat "$CURL_LOG")"; fi

# --- 5. tagPrefix: a project that tags the bare version -------------------
# thomluther/ha-anker-solix tags its releases "3.9.2.1", not "v3.9.2.1", so
# anker_solix's pin carries tagPrefix "". What the prefetcher is given has to
# be that same tag, because custom-component.nix builds it from the same
# field; and the field has to survive a rewrite, or the next bump would go
# looking for a "v" tag that does not exist.
pin_with_prefix 1.0 ""
release 1.1
manifest_at_tag_shape '[]'
run
if [ "$rc" = 2 ]; then pass "tagPrefix: exit 2"; else bad "tagPrefix: exit $rc ($(cat "$work/out"))"; fi
if [ "$(nix_calls)" = "flake prefetch --json github:owner/demo/1.1" ]; then pass "tagPrefix: prefetched the bare tag"; else bad "tagPrefix: nix called with: $(nix_calls)"; fi
# The whole pin, not just the prefix: a rewrite that dropped the version or
# the hash while keeping the field would otherwise pass, and so would no
# rewrite at all, since the fixture already carries the prefix.
if [ "$(jq -c . "$pin")" = "{\"repo\":\"owner/demo\",\"version\":\"1.1\",\"tagPrefix\":\"\",\"hash\":\"$NEW_HASH\",\"requirements\":[]}" ]; then pass "tagPrefix: pin rewritten with the prefix kept, in field order"; else bad "tagPrefix: pin is $(jq -c . "$pin")"; fi

pin_with_prefix 1.0 "" demo.zip
release 1.2 demo.zip
manifest_with
run
if [ "$rc" = 2 ]; then pass "tagPrefix asset: exit 2"; else bad "tagPrefix asset: exit $rc ($(cat "$work/out"))"; fi
if [ "$(nix_calls)" = "store prefetch-file --unpack --json https://github.com/owner/demo/releases/download/1.2/demo.zip" ]; then pass "tagPrefix: asset URL uses the bare tag"; else bad "tagPrefix: nix called with: $(nix_calls)"; fi
if [ "$(jq -c . "$pin")" = "{\"repo\":\"owner/demo\",\"version\":\"1.2\",\"tagPrefix\":\"\",\"asset\":\"demo.zip\",\"hash\":\"$NEW_HASH\",\"requirements\":[]}" ]; then pass "tagPrefix asset: pin rewritten with prefix and asset, in field order"; else bad "tagPrefix asset: pin is $(jq -c . "$pin")"; fi

# A release that is not tagged in the pin's form is refused before the pin is
# written: with prefix "" a "v1.3" tag leaves the "v" on the version.
pin_with_prefix 1.0 ""
release v1.3
manifest_at_tag_shape '[]'
before="$(cat "$pin")"
run
if [ "$rc" = 1 ] && grep -q "unexpected release tag: v1.3" "$work/out"; then pass "tagPrefix: a tag in another form is refused"; else bad "tagPrefix: exit $rc ($(cat "$work/out"))"; fi
if [ "$(cat "$pin")" = "$before" ]; then pass "tagPrefix: refused tag leaves the pin alone"; else bad "tagPrefix: pin changed to $(jq -c . "$pin")"; fi

# A pin that says nothing keeps the "v" default and gains no field.
pin_with 1.0
release v1.1
manifest_at_tag_shape '[]'
run
if [ "$(nix_calls)" = "flake prefetch --json github:owner/demo/v1.1" ]; then pass "tagPrefix: the default is still v"; else bad "tagPrefix: nix called with: $(nix_calls)"; fi
if [ "$(jq -r 'has("tagPrefix")' "$pin")" = false ]; then pass "tagPrefix: absent stays absent"; else bad "tagPrefix: pin gained $(jq -c .tagPrefix "$pin")"; fi

# --- 6. failures: exit 1 and leave the pin alone --------------------------
expect_failure() { # label expected-message nix-calls-allowed(yes|no)
	if [ "$rc" = 1 ]; then pass "$1: exit 1"; else bad "$1: exit $rc"; fi
	if [ "$(cat "$pin")" = "$before" ]; then pass "$1: pin untouched"; else bad "$1: pin changed to $(jq -c . "$pin")"; fi
	if grep -qF "$2" "$work/out"; then pass "$1: says '$2'"; else bad "$1: output was $(cat "$work/out")"; fi
	if [ "$3" = no ] && [ -n "$(nix_calls)" ]; then bad "$1: prefetched $(nix_calls)"; fi
}

pin_with 1.0 demo.zip
release v1.1 other.zip
manifest_with
before="$(cat "$pin")"
run
expect_failure "asset missing from release" "has no asset named demo.zip" no

pin_with 1.0 '../evil.zip'
release v1.1 '../evil.zip'
manifest_with
before="$(cat "$pin")"
run
expect_failure "invalid asset name" "unexpected asset" no

pin_with 1.0 demo.zip
release v1.1 demo.zip
manifest_with
before="$(cat "$pin")"
MOCK_NIX_FAIL=1 run
expect_failure "asset prefetch fails" "could not prefetch https://github.com/owner/demo/releases/download/v1.1/demo.zip" yes

pin_with 1.0
release v1.1
manifest_at_tag_shape '[]'
before="$(cat "$pin")"
MOCK_NIX_FAIL=1 run
expect_failure "tag prefetch fails" "could not prefetch tag v1.1" yes

pin_with 1.0 demo.zip
release 'v1.1-beta' demo.zip
manifest_with
before="$(cat "$pin")"
run
expect_failure "non-numeric tag" "unexpected release tag" no

# The source carries no manifest at either shape: the requirements cannot be
# read, so the pin is not written at all rather than written without them.
pin_with 1.0 demo.zip
release v1.1 demo.zip
rm -rf "$SRC"
mkdir -p "$SRC"
before="$(cat "$pin")"
run
expect_failure "no manifest in the source" "no manifest.json for demo" yes

# A git requirement this script cannot prefetch must stop the bump, not be
# silently dropped from the pin.
pin_with 1.0 demo.zip
release v1.1 demo.zip
manifest_with 'thing@git+https://gitlab.com/owner/thing.git@a6dbc72'
before="$(cat "$pin")"
run
expect_failure "non-GitHub git requirement" "only github.com is supported" yes

pin_with 1.0 demo.zip
release v1.1 demo.zip
manifest_with 'thing@git+https://github.com/owner/thing.git@nothexatall'
before="$(cat "$pin")"
run
expect_failure "malformed commit in a git requirement" "unexpected commit in" yes

pin_with 1.0 demo.zip
release v1.1 demo.zip
manifest_with "$GIT_REQ"
before="$(cat "$pin")"
MOCK_CURL_COMMIT_FAIL=1 run
expect_failure "commit lookup fails" "could not query commit" yes

# A listed PyPI package must end up resolved, or its .nix file would build
# from a stale or missing entry.
pypi_failure() { # label expected-message requirement...
	local label="$1" message="$2"
	shift 2
	pin_with_pypi '{"tendcam": {"version": "1.0.0", "hash": "sha256-OLD"}}'
	release v1.1 demo.zip
	manifest_with "$@"
	before="$(cat "$pin")"
	run
	expect_failure "$label" "$message" yes
}
pypi_failure "listed package dropped" "does not pin it to an exact version" 'other==1.0'
pypi_failure "listed package unpinned" "does not pin it to an exact version" 'tendcam>=1.0'
pypi_failure "listed package with a marker" "does not pin it to an exact version" 'tendcam==1.0.1; python_version > "3"'
MOCK_PYPI_FAIL=1 pypi_failure "PyPI lookup fails" "could not query tendcam 1.0.1 on PyPI" 'tendcam==1.0.1'
MOCK_PYPI_NO_SDIST=1 pypi_failure "no sdist on PyPI" "has no sdist named tendcam-1.0.1.tar.gz" 'tendcam==1.0.1'

pin_with_pypi '["tendcam"]'
release v1.1 demo.zip
manifest_with 'tendcam==1.0.1'
before="$(cat "$pin")"
run
expect_failure "pypiRequirements is not an object" "is not an object" yes

exit "$fail"
