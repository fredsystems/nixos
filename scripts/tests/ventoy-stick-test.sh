#!/usr/bin/env bash
#
# ventoy-stick-test.sh -- hermetic tests for `scripts/ventoy-stick.sh check`,
# which track-ventoy-stick.yaml runs, using a mock curl and nix.
#
# Covers each track's "is the stick behind?" rule and that every upstream
# source that disappears or changes shape is an error rather than a silent
# "up to date".
#
# No network, no Nix daemon: runs as a flake check
# (`.#checks.<system>.ventoy-stick`) and as a pre-commit hook.
#
# Usage: bash scripts/tests/ventoy-stick-test.sh   (from the repo root)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/ventoy-stick.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fx="$work/fixtures"
mkdir -p "$fx" "$work/bin"

# Mocks get bash's absolute path: the flake-check sandbox has no
# /usr/bin/env.
BASH_BIN="$(command -v bash)"

# curl serves one fixture file per upstream URL (a missing file is an HTTP
# error). For `-w %{redirect_url}` it prints the fixture's content, which is
# the redirect target. When $MOCK_PARTIAL names a fixture, curl prints it and
# then fails, like a transfer cut off after a usable prefix.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
url="${!#}"
case "$url" in
https://fedoraproject.org/releases.json) f=fedora ;;
https://changelogs.ubuntu.com/meta-release) f=ubuntu ;;
*nix-releases.s3.amazonaws.com*) f=s3 ;;
https://channels.nixos.org/nixos-*/latest-nixos-graphical-x86_64-linux.iso)
	f="channel-$(sed -E 's|.*/nixos-([0-9.]+)/.*|\1|' <<<"$url")"
	;;
https://raw.githubusercontent.com/pbatard/Fido/master/Fido.ps1) f=fido ;;
*) exit 6 ;;
esac
[ -f "$MOCK_FIXTURES/$f" ] || exit 22
cat "$MOCK_FIXTURES/$f"
[ "$f" != "${MOCK_PARTIAL:-}" ] || exit 18
MOCK
} >"$work/bin/curl"

# nix eval prints $MOCK_VENTOY as nixpkgs' ventoy version, or fails when it
# is empty.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
[ "$1" = eval ] || exit 64
[ -n "${MOCK_VENTOY:-}" ] || exit 1
printf '%s' "$MOCK_VENTOY"
MOCK
} >"$work/bin/nix"
chmod +x "$work/bin/curl" "$work/bin/nix"

export PATH="$work/bin:$PATH" MOCK_FIXTURES="$fx"
# 2026-12-12T00:00:00Z
export VENTOY_STICK_NOW=1797033600

FAIL=0
bad() {
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s\n' "$*" >&2
}

fedora_fixture() {
	# A beta and a netinst entry that must both be ignored.
	cat >"$fx/fedora" <<EOF
[
  {"version": "$1", "arch": "x86_64", "variant": "Workstation",
   "link": "https://download.fedoraproject.org/pub/fedora/linux/releases/$1/Workstation/x86_64/iso/Fedora-Workstation-Live-$1-1.4.x86_64.iso"},
  {"version": "$1", "arch": "x86_64", "variant": "Server",
   "link": "https://download.fedoraproject.org/pub/fedora/linux/releases/$1/Server/x86_64/iso/Fedora-Server-dvd-x86_64-$1-1.4.iso"},
  {"version": "$1", "arch": "x86_64", "variant": "Server",
   "link": "https://download.fedoraproject.org/pub/fedora/linux/releases/$1/Server/x86_64/iso/Fedora-Server-netinst-x86_64-$1-1.4.iso"},
  {"version": "99 Beta", "arch": "x86_64", "variant": "Workstation",
   "link": "https://download.fedoraproject.org/pub/fedora/linux/releases/test/99_Beta/Workstation/x86_64/iso/Fedora-Workstation-Live-99_Beta-1.1.x86_64.iso"},
  {"version": "$1", "arch": "aarch64", "variant": "Workstation",
   "link": "https://download.fedoraproject.org/pub/fedora/linux/releases/$1/Workstation/aarch64/images/Fedora-Workstation-$1-1.4.aarch64.raw.xz"}
]
EOF
}

# ubuntu_fixture <version line>...: one supported release per argument, plus
# an unsupported old one.
ubuntu_fixture() {
	{
		printf 'Dist: oldie\nName: Old\nVersion: 20.10\nSupported: 0\n\n'
		for v in "$@"; do
			printf 'Dist: d%s\nName: N\nVersion: %s\nDate: x\nSupported: 1\n\n' "${v%% *}" "$v"
		done
	} >"$fx/ubuntu"
}

# s3_fixture <release>...: the bucket's top-level folders.
s3_fixture() {
	{
		echo '<ListBucketResult><IsTruncated>false</IsTruncated>'
		for r in "$@"; do echo "<CommonPrefixes><Prefix>nixos/$r/</Prefix></CommonPrefixes>"; done
		echo '<CommonPrefixes><Prefix>nixos/26.11-small/</Prefix></CommonPrefixes>'
		echo '<CommonPrefixes><Prefix>nixos/unstable/</Prefix></CommonPrefixes>'
		echo '</ListBucketResult>'
	} >"$fx/s3"
}

channel_fixture() {
	echo "https://releases.nixos.org/nixos/$1/nixos-$2/nixos-graphical-$2-x86_64-linux.iso" >"$fx/channel-$1"
}

fido_fixture() {
	cat >"$fx/fido" <<EOF
\$WindowsVersions = @(
	@(
		@("Windows 11", "windows11"),
		@(
			"$1",
			# a comment
			@("Windows 11 Home/Pro/Edu", @(3813, 3816))
		)
	),
	@(
		@("Windows 10", "Windows10ISO"),
		@(
			"22H2 v1 (Build 19045.2965 - 2023.05)",
			@("Windows 10 Home/Pro/Edu", 2618)
		)
	)
)
EOF
}

# stick_json <ventoy> <fedora> <ubuntu-lts> <nixos-version> <nixos-built>
#   <windows> [<ubuntu-interim>]
stick_json() {
	jq -n --arg ventoy "$1" --arg fedora "$2" --arg lts "$3" --arg nixos "$4" \
		--arg built "$5" --arg win "$6" --arg interim "${7:-}" '
		{serial: "S", ventoy: $ventoy, isos: ({
			"fedora-workstation": {version: $fedora, file: "f"},
			"fedora-server": {version: $fedora, file: "f"},
			"ubuntu-desktop-lts": {version: $lts, file: "f"},
			"ubuntu-server-lts": {version: $lts, file: "f"},
			"nixos-graphical": {version: $nixos, built: $built, file: "f"},
			"windows11": {version: $win, file: "f"}
		} + (if $interim == "" then {} else {
			"ubuntu-desktop-interim": {version: $interim, file: "f"},
			"ubuntu-server-interim": {version: $interim, file: "f"}
		} end))}' >"$work/stick.json"
}

# A world where the "current" stick below is up to date.
reset() {
	rm -f "$fx"/*
	export MOCK_VENTOY=1.1.18 MOCK_PARTIAL=
	fedora_fixture 45
	ubuntu_fixture '26.04.1 LTS' '25.10'
	s3_fixture 25.11 26.05 26.11
	channel_fixture 26.11 26.11.2099.66c57d832198
	fido_fixture '26H2 (Build 26300.9457 - 2026.09)'
	stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 26H2
}

run() {
	status=0
	bash "$SCRIPT" check "$work/stick.json" >"$work/out" 2>"$work/err" || status=$?
}

# expect <name> <jq filter over the findings that must yield true>
expect() {
	run
	if [ "$status" -ne 0 ]; then
		bad "$1: exit $status, expected 0: $(cat "$work/err")"
		return
	fi
	jq -e "$2" "$work/out" >/dev/null || bad "$1: findings do not satisfy '$2': $(jq -c . "$work/out")"
}

# refused <name> <pattern expected on stderr>: exit 1 and no findings.
refused() {
	run
	[ "$status" -eq 1 ] || bad "$1: exit $status, expected 1"
	[ ! -s "$work/out" ] || bad "$1: printed findings despite failing: $(cat "$work/out")"
	grep -q -- "$2" "$work/err" || bad "$1: stderr lacks '$2': $(cat "$work/err")"
}

# ids <id>...: a filter matching exactly these finding ids, in order.
ids() {
	jq -nc '$ARGS.positional' --args "$@"
}

# --- Up to date -----------------------------------------------------------

reset
expect 'current' '. == []'

# Windows: an unnumbered release is v1, matching "26H2 v1".
reset
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 '26H2 v1'
expect 'windows v1' '. == []'

# Windows: a refresh Fido has not listed yet is ahead, not a downgrade.
reset
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 '26H2 v2'
expect 'windows ahead of fido' '. == []'

# Windows by build (Windows11_Client_x64_<lang>_<build>.iso naming): the
# build in Fido's label is current, a newer one is fine, an older one is
# behind, and a label without a build cannot be compared.
reset
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 '26300.9457'
expect 'windows build current' '. == []'
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 '26300.9600'
expect 'windows build ahead' '. == []'
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 '26200.7000'
expect 'windows build behind' '[.[].id] == ["windows11"] and .[0].action == "manual" and .[0].want == "26300.9457 (26H2 v1)"'
fido_fixture '26H2'
refused 'windows build, no build in fido' 'no build number in Fido'

# --- Behind ---------------------------------------------------------------

# The stick as seeded: Fedora 44, Ubuntu 26.04, Windows 25H2 v2, and an
# interim newer than the LTS that is not on the stick.
reset
ubuntu_fixture '26.04.1 LTS' '26.10'
fido_fixture '26H2 (Build 26300.9457 - 2026.09)'
stick_json 1.1.18 44-1.7 26.04 26.11.937.dd3cfcafd316 2026-12-04 '25H2 v2'
expect 'seeded' "[.[].id] == $(ids fedora-workstation fedora-server ubuntu-desktop-lts ubuntu-desktop-interim ubuntu-server-lts ubuntu-server-interim windows11)"
expect 'seeded actions' '[.[].action] == ["update","update","update","add","update","add","manual"]'
expect 'seeded fedora want' '.[0].want == "45-1.4" and (.[0].link | endswith("/Fedora-Workstation-Live-45-1.4.x86_64.iso"))'
expect 'seeded server is the dvd' '.[1].link | endswith("/Fedora-Server-dvd-x86_64-45-1.4.iso")'
expect 'seeded ubuntu want' '.[2].want == "26.04.1" and .[3].want == "26.10"'
expect 'seeded windows' '.[6].have == "25H2 v2" and .[6].want == "26H2 v1"'

# nixpkgs moved Ventoy on.
reset
export MOCK_VENTOY=1.1.19
expect 'ventoy behind' "[.[].id] == $(ids ventoy) and .[0].want == \"1.1.19\""

# A stick ahead of nixpkgs (updated by hand) is not "behind".
reset
stick_json 1.1.19 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 26H2
expect 'ventoy ahead' '. == []'

# NixOS: exactly 30 days old is still fine, 31 is not.
reset
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-11-12 26H2
expect 'nixos 30 days' '. == []'
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-11-11 26H2
expect 'nixos 31 days' "[.[].id] == $(ids nixos-graphical) and (.[0].note | test(\"31 days\")) and .[0].want == \"26.11.2099.66c57d832198\""

# NixOS: a new release is out, however fresh the stick's ISO.
reset
s3_fixture 26.05 26.11 27.05
channel_fixture 27.05 27.05.12.0123456789ab
expect 'nixos new release' "[.[].id] == $(ids nixos-graphical) and (.[0].note | test(\"27.05 is out\"))"

# NixOS: a release still in beta does not count.
reset
s3_fixture 26.05 26.11 27.05
channel_fixture 27.05 27.05beta88.0123456789ab
expect 'nixos beta' '. == []'

# Ubuntu: once the newest release is the LTS, an interim on the stick goes.
reset
ubuntu_fixture '26.04.1 LTS' '25.10'
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 26H2 25.10
expect 'interim removed' "[.[].id] == $(ids ubuntu-desktop-interim ubuntu-server-interim) and ([.[].action] | unique) == [\"remove\"]"

# Ubuntu: an older interim on the stick is updated to the newer one.
reset
ubuntu_fixture '26.04.1 LTS' '26.10'
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 26H2 25.10
expect 'interim updated' "[.[].id] == $(ids ubuntu-desktop-interim ubuntu-server-interim) and .[0].want == \"26.10\""

# Ubuntu: a new LTS supersedes the interim.
reset
ubuntu_fixture '26.04.1 LTS' '26.10' '28.04 LTS'
stick_json 1.1.18 45-1.4 26.04.1 26.11.937.dd3cfcafd316 2026-12-04 26H2 26.10
expect 'new lts' "[.[].id] == $(ids ubuntu-desktop-lts ubuntu-desktop-interim ubuntu-server-lts ubuntu-server-interim) and .[0].want == \"28.04\" and .[1].action == \"remove\""

# A required item missing from the stick is an "add".
reset
jq 'del(.isos["fedora-server"])' "$work/stick.json" >"$work/s" && mv "$work/s" "$work/stick.json"
expect 'missing item' "[.[].id] == $(ids fedora-server) and .[0].action == \"add\""

# --- Upstream changed shape: errors, never "up to date" -------------------

reset
jq '.isos.debian = {version: "13", file: "d.iso"}' "$work/stick.json" >"$work/s" && mv "$work/s" "$work/stick.json"
refused 'unknown track' 'unknown track(s)'

reset
export MOCK_VENTOY=
refused 'ventoy eval fails' 'could not evaluate'

reset
export MOCK_VENTOY='1.1.19-beta'
refused 'ventoy odd version' 'unexpected nixpkgs ventoy version'

reset
rm "$fx/fedora"
refused 'fedora gone' 'could not fetch https://fedoraproject.org/releases.json'

reset
jq 'map(select(.link | test("Server-dvd") | not))' "$fx/fedora" >"$work/f" && mv "$work/f" "$fx/fedora"
refused 'fedora dvd renamed' 'Fedora 45 Server has no single x86_64 ISO'

# A new release that renamed its ISOs must not fall back to the older one
# (which the stick already has, so it would read as "up to date").
reset
jq '. + [
	{version: "46", arch: "x86_64", variant: "Workstation",
	 link: "https://example.invalid/46/Fedora-Workstation-46-1.1-x86_64.iso"}
]' "$fx/fedora" >"$work/f" && mv "$work/f" "$fx/fedora"
refused 'fedora newest renamed' 'Fedora 46 Workstation has no single x86_64 ISO'

# Transfers cut off after a usable prefix are errors, even where the prefix
# alone would parse as "up to date".
for f in fedora ubuntu s3 channel-26.11 fido; do
	reset
	export MOCK_PARTIAL="$f"
	refused "partial $f" 'could not fetch'
done

reset
ubuntu_fixture '26.04.1 LTS' '26.10.1beta'
refused 'ubuntu odd version' 'unexpected Ubuntu version'

reset
ubuntu_fixture '25.10'
refused 'ubuntu no lts' 'no supported Ubuntu LTS'

reset
sed -i 's/<IsTruncated>false/<IsTruncated>true/' "$fx/s3"
refused 's3 truncated' 'truncated'

reset
s3_fixture
refused 's3 empty' 'no NixOS releases'

reset
channel_fixture 26.11 26.11-something-else
refused 'nixos channel renamed' 'unexpected NixOS 26.11 channel ISO'

reset
rm "$fx/channel-26.11"
refused 'nixos channel gone' 'could not fetch https://channels.nixos.org/nixos-26.11/'

reset
jq '.isos["nixos-graphical"].built = ""' "$work/stick.json" >"$work/s" && mv "$work/s" "$work/stick.json"
refused 'nixos no built' 'no "built" date'

reset
fido_fixture 'Windows 11 2026 Update'
refused 'fido label changed' 'unexpected Windows 11 release label'

reset
sed -i 's/"windows11"/"win11"/' "$fx/fido"
refused 'fido table changed' 'no Windows 11 release'

reset
rm "$fx/fido"
refused 'fido gone' 'could not fetch'

if [ "$FAIL" -ne 0 ]; then
	echo "ventoy-stick-test: $FAIL failure(s)" >&2
	exit 1
fi
echo "ventoy-stick-test: all cases passed"
