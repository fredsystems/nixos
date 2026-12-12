#!/usr/bin/env bash
#
# ventoy-stick-sync-test.sh -- hermetic tests for `scripts/ventoy-stick.sh
# sync`, using directories in place of the stick's partitions
# (VENTOY_STICK_TEST_ROOT), a real GnuPG test key, a local bare git repo as
# origin, and mock curl, nix, ventoy, gh and cp.
#
# What must hold: nothing reaches the stick unless its signature and hash
# verify; a failed copy or upgrade stops before anything is recorded; old
# files are only deleted when confirmed; the record PR carries exactly what
# is on the stick afterwards; and the checkout sync runs from is untouched.
#
# No network, no Nix daemon: runs as a flake check
# (`.#checks.<system>.ventoy-stick-sync`) and as a pre-commit hook.
#
# Usage: bash scripts/tests/ventoy-stick-sync-test.sh   (from the repo root)

set -euo pipefail

# Run as a pre-commit hook, git exports GIT_INDEX_FILE and friends for the
# outer repository; the scratch repositories below must not inherit them.
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_PREFIX GIT_OBJECT_DIRECTORY GIT_COMMON_DIR

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/ventoy-stick.sh"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fx="$work/fx"
mkdir -p "$fx" "$work/bin"
BASH_BIN="$(command -v bash)"
REAL_CP="$(command -v cp)"

export HOME="$work/home" GIT_CONFIG_GLOBAL="$work/gitconfig"
mkdir -p "$HOME"
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main

# --- signing key ------------------------------------------------------------

export GNUPGHOME="$work/gnupg"
mkdir -m 700 "$GNUPGHOME"
gpg --batch -q --passphrase '' --quick-gen-key 'Test Signer <test@example.invalid>' ed25519 sign never 2>/dev/null
KEY_FPR="$(gpg --with-colons --list-keys 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
gpg --armor --export "$KEY_FPR" >"$work/key.asc" 2>/dev/null
# A second key, for "the keyserver returned the wrong key".
OTHER_HOME="$work/gnupg-other"
mkdir -m 700 "$OTHER_HOME"
GNUPGHOME="$OTHER_HOME" gpg --batch -q --passphrase '' --quick-gen-key 'Other <o@example.invalid>' ed25519 sign never 2>/dev/null
GNUPGHOME="$OTHER_HOME" gpg --armor --export >"$work/other.asc"
export VENTOY_STICK_UBUNTU_KEY="$KEY_FPR"

# --- mocks ------------------------------------------------------------------

# curl: GET bodies, HEAD headers (-I) and redirect targets (-w) from
# $MOCK_FX/<url with every non [A-Za-z0-9._-] byte replaced by _>{,.head,
# .redirect}. A missing body is an HTTP error.
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
head=0 wout=0 out=""
while [ $# -gt 1 ]; do
	case "$1" in
	-I | -fsSI) head=1 ;;
	-w) wout=1; shift ;;
	-o) out="$2"; shift ;;
	-C) shift ;;
	esac
	shift
done
url="$1"
key="$MOCK_FX/$(printf '%s' "$url" | tr -c 'A-Za-z0-9._-' '_')"
echo "$url" >>"$MOCK_FX/../curl.log"
if [ "$head" = 1 ]; then
	[ -f "$key.head" ] || exit 22
	cat "$key.head"
elif [ "$wout" = 1 ]; then
	[ -f "$key.redirect" ] && cat "$key.redirect"
	exit 0
else
	[ -f "$key" ] || exit 22
	if [ -n "$out" ] && [ "$out" != /dev/null ]; then
		cat "$key" >"$out"
	else
		cat "$key"
	fi
fi
MOCK
} >"$work/bin/curl"

{
	echo "#!$BASH_BIN"
	# shellcheck disable=SC2016 # written into the mock, expanded there
	echo '[ "$1" = eval ] && printf %s "$MOCK_VENTOY"'
} >"$work/bin/nix"

# ventoy -u: "upgrades" the test stick to $MOCK_VENTOY unless
# MOCK_VENTOY_DECLINE=1 (like answering "n", which exits 0).
{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
echo "ventoy $*" >>"$MOCK_FX/../ventoy.log"
[ "${MOCK_VENTOY_DECLINE:-0}" = 1 ] && exit 0
sed -i "s/VENTOY_VERSION=\"[0-9.]*\"/VENTOY_VERSION=\"$MOCK_VENTOY\"/" "$VENTOY_STICK_TEST_ROOT/efi/grub/grub.cfg"
MOCK
} >"$work/bin/ventoy"

{
	echo "#!$BASH_BIN"
	cat <<'MOCK'
[ "$1 $2" = "auth status" ] && exit 0
printf '%s\n' "$*" >>"$MOCK_FX/../gh.log"
echo https://github.com/example/nixos/pull/1
MOCK
} >"$work/bin/gh"

# cp: copies, but corrupts copies onto the stick when MOCK_CORRUPT_COPY=1.
{
	echo "#!$BASH_BIN"
	echo "\"$REAL_CP\" \"\$@\" || exit"
	# shellcheck disable=SC2016 # written into the mock, expanded there
	echo '[ "${MOCK_CORRUPT_COPY:-0}" = 1 ] && case "${!#}" in */data/*) echo corrupt >>"${!#}" ;; esac'
	echo 'exit 0'
} >"$work/bin/cp"
# Real-device tools, present only so the "stick not plugged in" case gets
# past the tool check; they must never be reached in test mode.
for tool in udisksctl lsblk findmnt sudo; do
	printf '#!%s\necho "%s must not run in tests" >&2\nexit 99\n' "$BASH_BIN" "$tool" >"$work/bin/$tool"
done
chmod +x "$work/bin"/*
export PATH="$work/bin:$PATH" MOCK_FX="$fx"

# --- upstream fixtures ------------------------------------------------------

key_of() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }
serve() { printf '%s' "$2" >"$fx/$(key_of "$1")"; }
serve_file() { "$REAL_CP" "$2" "$fx/$(key_of "$1")"; }

F=https://download.fedoraproject.org/pub/fedora/linux/releases/45
U=https://releases.ubuntu.com
N=https://releases.nixos.org/nixos/26.11/nixos-26.11.2099.66c57d832198
NISO=nixos-graphical-26.11.2099.66c57d832198-x86_64-linux.iso

upstream() {
	rm -f "$fx"/*
	serve https://fedoraproject.org/releases.json "$(jq -n --arg f "$F" '[
		{version: "45", arch: "x86_64", variant: "Workstation", link: "\($f)/Workstation/x86_64/iso/Fedora-Workstation-Live-45-1.4.x86_64.iso"},
		{version: "45", arch: "x86_64", variant: "Server", link: "\($f)/Server/x86_64/iso/Fedora-Server-dvd-x86_64-45-1.4.iso"}]')"
	serve https://changelogs.ubuntu.com/meta-release "$(printf 'Dist: a\nVersion: 26.04.1 LTS\nSupported: 1\n\nDist: b\nVersion: 26.10\nSupported: 1\n')"
	serve 'https://nix-releases.s3.amazonaws.com/?delimiter=/&prefix=nixos/' \
		'<r><IsTruncated>false</IsTruncated><Prefix>nixos/26.05/</Prefix><Prefix>nixos/26.11/</Prefix></r>'
	printf '%s' "$N/$NISO" >"$fx/$(key_of https://channels.nixos.org/nixos-26.11/latest-nixos-graphical-x86_64-linux.iso).redirect"
	printf '%s' "$N/$NISO" >"$fx/$(key_of https://channels.nixos.org/nixos-26.05/latest-nixos-graphical-x86_64-linux.iso).redirect"
	serve https://raw.githubusercontent.com/pbatard/Fido/master/Fido.ps1 \
		"$(printf '@("Windows 11", "windows11"),\n@(\n"26H2 (Build 1 - 2026.09)",\n')"

	# ISO bodies, and the signed lists that vouch for them.
	local body name
	for name in Fedora-Workstation-Live-45-1.4.x86_64.iso Fedora-Server-dvd-x86_64-45-1.4.iso \
		ubuntu-26.04.1-desktop-amd64.iso ubuntu-26.04.1-live-server-amd64.iso \
		ubuntu-26.10-desktop-amd64.iso ubuntu-26.10-live-server-amd64.iso "$NISO"; do
		body="iso:$name"
		printf '%s' "$body" >"$work/$name"
	done
	serve_file "$F/Workstation/x86_64/iso/Fedora-Workstation-Live-45-1.4.x86_64.iso" "$work/Fedora-Workstation-Live-45-1.4.x86_64.iso"
	serve_file "$F/Server/x86_64/iso/Fedora-Server-dvd-x86_64-45-1.4.iso" "$work/Fedora-Server-dvd-x86_64-45-1.4.iso"
	serve https://fedoraproject.org/fedora.gpg "$(cat "$work/key.asc")"
	for kind in Workstation Server; do
		name="$([ $kind = Workstation ] && echo Fedora-Workstation-Live-45-1.4.x86_64.iso || echo Fedora-Server-dvd-x86_64-45-1.4.iso)"
		printf 'SHA256 (%s) = %s\n' "$name" "$(sha256sum "$work/$name" | cut -d' ' -f1)" |
			gpg --batch -q --clearsign >"$work/CHECKSUM-$kind"
		serve_file "$F/$kind/x86_64/iso/Fedora-$kind-45-1.4-x86_64-CHECKSUM" "$work/CHECKSUM-$kind"
	done
	for v in 26.04.1 26.10; do
		: >"$work/SUMS-$v"
		for name in "ubuntu-$v-desktop-amd64.iso" "ubuntu-$v-live-server-amd64.iso"; do
			serve_file "$U/$v/$name" "$work/$name"
			printf '%s *%s\n' "$(sha256sum "$work/$name" | cut -d' ' -f1)" "$name" >>"$work/SUMS-$v"
		done
		gpg --batch -q --yes --detach-sign -o "$work/SUMS-$v.gpg" "$work/SUMS-$v"
		serve_file "$U/$v/SHA256SUMS" "$work/SUMS-$v"
		serve_file "$U/$v/SHA256SUMS.gpg" "$work/SUMS-$v.gpg"
	done
	serve "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$KEY_FPR" "$(cat "$work/key.asc")"
	serve_file "$N/$NISO" "$work/$NISO"
	serve "$N/$NISO.sha256" "$(sha256sum "$work/$NISO" | cut -d' ' -f1)  $NISO"
	printf 'HTTP/2 200\r\nlast-modified: Fri, 11 Dec 2026 02:00:00 GMT\r\n\r\n' >"$fx/$(key_of "$N/$NISO").head"
	export MOCK_VENTOY=1.1.18
}

# --- repo and stick -----------------------------------------------------------

OLD_RECORD='{
  "serial": "SERIAL",
  "ventoy": "1.1.18",
  "isos": {
    "fedora-server": {"version": "44-1.7", "file": "Fedora-Server-dvd-x86_64-44-1.7.iso"},
    "fedora-workstation": {"version": "44-1.7", "file": "Fedora-Workstation-Live-44-1.7.x86_64.iso"},
    "nixos-graphical": {"version": "26.11.937.dd3cfcafd316", "built": "2026-12-04", "file": "nixos-graphical-26.11.937.dd3cfcafd316-x86_64-linux.iso"},
    "ubuntu-desktop-lts": {"version": "26.04", "file": "ubuntu-26.04-desktop-amd64.iso"},
    "ubuntu-server-lts": {"version": "26.04", "file": "ubuntu-26.04-live-server-amd64.iso"},
    "windows11": {"version": "25H2 v2", "file": "Win11_25H2_English_x64_v2.iso"}
  }
}'

# reset <record json>: a fresh origin + checkout holding <record>, and a stick
# whose files match it.
reset() {
	rm -rf "$work/origin.git" "$work/repo" "$work/stick" "$work/staging" "$work"/*.log
	git init -q --bare "$work/origin.git"
	git init -q "$work/repo"
	mkdir -p "$work/repo/scripts" "$work/repo/ventoy"
	"$REAL_CP" "$SCRIPT" "$work/repo/scripts/ventoy-stick.sh"
	jq . <<<"$1" >"$work/repo/ventoy/stick.json"
	git -C "$work/repo" add -A
	git -C "$work/repo" commit -q -m init
	git -C "$work/repo" remote add origin "$work/origin.git"
	git -C "$work/repo" push -q origin main

	mkdir -p "$work/stick/data" "$work/stick/efi/grub"
	printf 'set VENTOY_VERSION="%s"\n' "$(jq -r .ventoy <<<"$1")" >"$work/stick/efi/grub/grub.cfg"
	local f
	for f in $(jq -r '.isos[].file' <<<"$1"); do echo "old:$f" >"$work/stick/data/$f"; done
	export VENTOY_STICK_TEST_ROOT="$work/stick" VENTOY_STAGING="$work/staging" VENTOY_STICK_NOW=1797033600
	export MOCK_VENTOY_DECLINE=0 MOCK_CORRUPT_COPY=0
	upstream
	installed_ventoy 1.1.19
}

# The Ventoy this "desktop" has installed, where sync looks for it: next to
# the resolved `ventoy` binary, in ../share/ventoy/ventoy/version.
installed_ventoy() {
	mkdir -p "$work/share/ventoy/ventoy"
	echo "$1" >"$work/share/ventoy/ventoy/version"
}

FAIL=0
bad() {
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s\n' "$*" >&2
}

run() {
	status=0
	(cd "$work/repo" && bash scripts/ventoy-stick.sh sync "$@") >"$work/out" 2>&1 || status=$?
}

stick_files() { find "$work/stick/data" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' '; }
pushed_record() { git -C "$work/origin.git" show "$(git -C "$work/origin.git" for-each-ref --format='%(refname)' refs/heads/ventoy-stick-* | head -n 1):ventoy/stick.json"; }
pushed_branches() { git -C "$work/origin.git" for-each-ref --format='%(refname:short)' 'refs/heads/ventoy-stick-*' | wc -l; }

# expect_untouched <name>: the stick still holds exactly the old files and
# nothing was pushed or proposed.
expect_untouched() {
	local before="$2"
	[ "$(stick_files)" = "$before" ] || bad "$1: stick changed: $(stick_files)"
	[ "$(pushed_branches)" = 0 ] || bad "$1: a record branch was pushed"
	[ ! -s "$work/gh.log" ] || bad "$1: a PR was opened"
}

# --- the full update ----------------------------------------------------------

reset "$OLD_RECORD"
export MOCK_VENTOY=1.1.19
run --yes
[ "$status" -eq 0 ] || bad "full: exit $status: $(cat "$work/out")"
want_files='Fedora-Server-dvd-x86_64-45-1.4.iso Fedora-Workstation-Live-45-1.4.x86_64.iso Win11_25H2_English_x64_v2.iso nixos-graphical-26.11.937.dd3cfcafd316-x86_64-linux.iso ubuntu-26.04.1-desktop-amd64.iso ubuntu-26.04.1-live-server-amd64.iso ubuntu-26.10-desktop-amd64.iso ubuntu-26.10-live-server-amd64.iso '
[ "$(stick_files)" = "$want_files" ] || bad "full: stick holds $(stick_files)"
[ "$(cat "$work/stick/data/ubuntu-26.10-desktop-amd64.iso")" = "iso:ubuntu-26.10-desktop-amd64.iso" ] || bad 'full: wrong content on the stick'
grep -q 'VENTOY_VERSION="1.1.19"' "$work/stick/efi/grub/grub.cfg" || bad 'full: Ventoy not upgraded'
grep -q 'ventoy -u test-stick' "$work/ventoy.log" || bad 'full: ventoy -u not run'
rec="$(pushed_record)"
[ "$(jq -r .ventoy <<<"$rec")" = 1.1.19 ] || bad "full: recorded ventoy $(jq -r .ventoy <<<"$rec")"
[ "$(jq -r '.isos["fedora-server"].version' <<<"$rec")" = 45-1.4 ] || bad 'full: fedora-server not recorded'
[ "$(jq -r '.isos["ubuntu-server-interim"].file' <<<"$rec")" = ubuntu-26.10-live-server-amd64.iso ] || bad 'full: interim not recorded'
[ "$(jq -r '.isos["ubuntu-desktop-lts"].sha256' <<<"$rec")" = "$(sha256sum "$work/ubuntu-26.04.1-desktop-amd64.iso" | cut -d' ' -f1)" ] || bad 'full: sha256 not recorded'
[ "$(jq -r '.isos["ubuntu-desktop-lts"].written' <<<"$rec")" = "$(date -u +%F)" ] || bad 'full: written date not recorded'
[ "$(jq -r '.isos["nixos-graphical"].built' <<<"$rec")" = 2026-12-04 ] || bad 'full: unchanged nixos lost its built date'
[ "$(jq -r '.isos.windows11.version' <<<"$rec")" = '25H2 v2' ] || bad 'full: windows not carried over'
[ "$(jq -r .serial <<<"$rec")" = SERIAL ] || bad 'full: serial lost'
grep -q -- '--base main' "$work/gh.log" || bad 'full: no PR opened'
grep -q 'fedora-server` | 44-1.7 | 45-1.4' "$work/gh.log" || bad "full: PR body lacks the change table: $(cat "$work/gh.log")"
grep -q 'windows11.*must be downloaded by hand' "$work/out" || bad 'full: no manual note for Windows'
[ "$(git -C "$work/repo" worktree list | wc -l)" = 1 ] || bad 'full: worktree left behind'
[ -z "$(git -C "$work/repo" branch --list 'ventoy-stick-*')" ] || bad 'full: local branch left behind'
[ "$(git -C "$work/repo" rev-parse --abbrev-ref HEAD)" = main ] || bad 'full: the checkout was switched'
git -C "$work/repo" diff --quiet || bad 'full: the checkout was modified'
[ -z "$(find "$work/stick/data" -name '.*.partial')" ] || bad 'full: partial files left on the stick'

# A second run over the updated stick: only the NixOS age moves on, nothing
# is downloaded again for the rest, and a record already matching needs no PR.
before="$(stick_files)"
git -C "$work/repo" checkout -q main
git -C "$work/repo" pull -q origin "$(git -C "$work/origin.git" for-each-ref --format='%(refname:short)' 'refs/heads/ventoy-stick-*' | head -n 1)" 2>/dev/null
: >"$work/gh.log"
run --yes
[ "$status" -eq 0 ] || bad "rerun: exit $status: $(cat "$work/out")"
grep -q 'no PR needed' "$work/out" || bad "rerun: expected no PR: $(tail -3 "$work/out")"
[ ! -s "$work/gh.log" ] || bad 'rerun: a PR was opened'

# --- dry run ------------------------------------------------------------------

reset "$OLD_RECORD"
before="$(stick_files)"
run --dry-run
[ "$status" -eq 0 ] || bad "dry run: exit $status"
expect_untouched 'dry run' "$before"
grep -q 'fedora-server: 44-1.7 -> 45-1.4' "$work/out" || bad 'dry run: no plan printed'
! grep -q "$NISO\|Fedora-Workstation-Live-45-1.4.x86_64.iso$" "$work/curl.log" || bad 'dry run: downloaded an ISO'

# --- refusals: nothing reaches the stick ------------------------------------------

reset "$OLD_RECORD"
before="$(stick_files)"
sed -i 's/= [0-9a-f]*/= 0000/' "$work/CHECKSUM-Server" # break the signed text
serve_file "$F/Server/x86_64/iso/Fedora-Server-45-1.4-x86_64-CHECKSUM" "$work/CHECKSUM-Server"
run --yes
[ "$status" -eq 1 ] || bad "bad signature: exit $status"
grep -q 'not correctly signed' "$work/out" || bad "bad signature: $(tail -2 "$work/out")"
expect_untouched 'bad signature' "$before"

reset "$OLD_RECORD"
before="$(stick_files)"
serve "$U/26.10/ubuntu-26.10-desktop-amd64.iso" 'tampered'
run --yes
[ "$status" -eq 1 ] || bad "bad hash: exit $status"
grep -q 'does not match its signed SHA-256' "$work/out" || bad "bad hash: $(tail -2 "$work/out")"
expect_untouched 'bad hash' "$before"
[ ! -e "$work/staging/ubuntu-26.10-desktop-amd64.iso" ] || bad 'bad hash: the bad download was kept'

reset "$OLD_RECORD"
before="$(stick_files)"
serve "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$KEY_FPR" "$(cat "$work/other.asc")"
run --yes
[ "$status" -eq 1 ] || bad "wrong key: exit $status"
grep -q 'the keyserver returned key' "$work/out" || bad "wrong key: $(tail -2 "$work/out")"
expect_untouched 'wrong key' "$before"

reset "$OLD_RECORD"
before="$(stick_files)"
rm "$fx/$(key_of "$N/$NISO.sha256")"
jq '.isos["nixos-graphical"].built = "2026-10-01"' "$work/repo/ventoy/stick.json" >"$work/r" && mv "$work/r" "$work/repo/ventoy/stick.json"
run --yes
[ "$status" -eq 1 ] || bad "no nixos sha256: exit $status"
expect_untouched 'no nixos sha256' "$before"

# Ventoy upgrade declined at its prompt: stop, record nothing.
reset "$OLD_RECORD"
export MOCK_VENTOY=1.1.19 MOCK_VENTOY_DECLINE=1
before="$(stick_files)"
run --yes
[ "$status" -eq 1 ] || bad "declined upgrade: exit $status"
grep -q 'still has Ventoy 1.1.18' "$work/out" || bad "declined upgrade: $(tail -2 "$work/out")"
expect_untouched 'declined upgrade' "$before"

# The desktop's own Ventoy lags the repo's pin (not rebuilt yet): stop
# before downloading anything.
reset "$OLD_RECORD"
export MOCK_VENTOY=1.1.19
installed_ventoy 1.1.18
before="$(stick_files)"
run --yes
[ "$status" -eq 1 ] || bad "stale desktop: exit $status"
grep -q 'this desktop has Ventoy 1.1.18, not 1.1.19: rebuild it first' "$work/out" || bad "stale desktop: $(tail -2 "$work/out")"
expect_untouched 'stale desktop' "$before"
[ -z "$(find "$work/staging" -type f 2>/dev/null)" ] || bad 'stale desktop: downloaded before checking'
[ ! -s "$work/ventoy.log" ] || bad 'stale desktop: ventoy ran'

# A copy that reads back wrong is not installed and nothing is recorded.
reset "$OLD_RECORD"
export MOCK_CORRUPT_COPY=1
before="$(stick_files)"
run --yes
[ "$status" -eq 1 ] || bad "bad copy: exit $status"
grep -q 'read back from the stick does not match' "$work/out" || bad "bad copy: $(tail -2 "$work/out")"
expect_untouched 'bad copy' "$before"

# --- deletion needs consent -----------------------------------------------------

# No terminal and no --yes: the new files go on, the old ones stay, and the
# record lists the new ones.
reset "$OLD_RECORD"
run
[ "$status" -eq 0 ] || bad "no consent: exit $status: $(tail -3 "$work/out")"
[ -e "$work/stick/data/Fedora-Server-dvd-x86_64-44-1.7.iso" ] || bad 'no consent: an old file was deleted'
[ -e "$work/stick/data/Fedora-Server-dvd-x86_64-45-1.4.iso" ] || bad 'no consent: the new file is missing'
[ "$(jq -r '.isos["fedora-server"].version' <<<"$(pushed_record)")" = 45-1.4 ] || bad 'no consent: record does not show the newest file'

# Two Windows ISOs (a new one copied by hand): the newest is recorded and the
# old one is offered for deletion.
reset "$OLD_RECORD"
echo new >"$work/stick/data/Win11_26H2_English_x64.iso"
run --yes
[ "$status" -eq 0 ] || bad "manual windows: exit $status: $(tail -3 "$work/out")"
[ ! -e "$work/stick/data/Win11_25H2_English_x64_v2.iso" ] || bad 'manual windows: superseded ISO kept'
[ "$(jq -r '.isos.windows11.version' <<<"$(pushed_record)")" = '26H2 v1' ] || bad 'manual windows: new ISO not recorded'

# Files the script does not know are reported and left alone.
reset "$OLD_RECORD"
echo x >"$work/stick/data/memtest.iso"
run --yes
grep -q 'not tracked, left alone: memtest.iso' "$work/out" || bad 'unknown file: not reported'
[ -e "$work/stick/data/memtest.iso" ] || bad 'unknown file: deleted'

# The wrong stick (serial not present) in real mode is refused up front.
reset "$OLD_RECORD"
unset VENTOY_STICK_TEST_ROOT
run --dry-run
[ "$status" -eq 1 ] || bad "missing stick: exit $status"
grep -q 'is not plugged in' "$work/out" || bad "missing stick: $(tail -2 "$work/out")"

if [ "$FAIL" -ne 0 ]; then
	echo "ventoy-stick-sync-test: $FAIL failure(s)" >&2
	exit 1
fi
echo "ventoy-stick-sync-test: all cases passed"
