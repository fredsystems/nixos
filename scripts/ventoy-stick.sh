#!/usr/bin/env bash
#
# ventoy-stick.sh -- keep track of what is on the Ventoy USB stick and whether
# it is out of date.
#
# ventoy/stick.json records what is on the stick. `sync` writes it from the
# stick itself after updating it; it is never guessed. `check` compares it
# with upstream and reports what to update.
#
# USAGE
#
#   ventoy-stick.sh check [stick.json]
#
#   Prints a JSON array of findings on stdout, one per item that needs
#   attention (empty when the stick is current), and a summary on stderr.
#   Each finding: {id, have, want, action, link, note, download}, where
#   action is "update", "add", "remove", "manual" (an update that cannot
#   be downloaded automatically) or "wait" (stale, but upstream has nothing
#   newer to install yet).
#
#   ventoy-stick.sh sync [--dry-run] [--yes]
#
#   Run by hand on a desktop with the stick plugged in, from this checkout:
#   updates the stick and opens a PR recording it. --dry-run only prints the
#   plan; --yes deletes replaced ISOs without asking. See "sync" below.
#
# TRACKS (keys of .isos in stick.json)
#
#   fedora-workstation, fedora-server
#       latest stable Fedora (fedoraproject.org/releases.json)
#   ubuntu-desktop-lts, ubuntu-server-lts
#       newest LTS point release (changelogs.ubuntu.com/meta-release)
#   ubuntu-desktop-interim, ubuntu-server-interim
#       newest interim release, wanted only while it is newer than the
#       newest LTS; otherwise it should not be on the stick
#   nixos-graphical
#       latest stable NixOS release; stale once its build ("built") is more
#       than 30 days old or a newer release is out
#   windows11
#       latest release in Fido's release table (github.com/pbatard/Fido);
#       Microsoft offers no stable download URL, so this is always manual
#
#   Ventoy itself (.ventoy) tracks the ventoy package in this flake's nixpkgs
#   pin, the version the stick can actually be updated to.
#
# Any upstream source that cannot be fetched or no longer looks the way this
# script expects is an error, never a silent "up to date".
#
# Requires bash, curl, jq, GNU coreutils (sort -V, date -d) and nix on PATH.
# VENTOY_STICK_NOW (seconds since the epoch) overrides the current time.
#
# EXIT CODES
#
#   0  check ran; findings (possibly none) on stdout
#   1  error

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
nixos_max_age_days=30

die() {
	echo "ventoy-stick: $*" >&2
	exit 1
}

# fetch and redirect_of run inside $(...), where die only ends the subshell,
# so every caller must `|| exit 1`; otherwise a failed or partial transfer
# would be parsed as if it were complete.
fetch() {
	curl -fsSL --retry 3 "$1" || die "could not fetch $1"
}

# Prints the target of a redirect, or nothing when there is none.
redirect_of() {
	curl -fsS --retry 3 -o /dev/null -w '%{redirect_url}' "$1" || die "could not fetch $1"
}

# True when version $1 sorts strictly before version $2.
older() {
	[ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]
}

findings="[]"
# add_finding <id> <have> <want> <action> <link> <note> [download]
# download is the direct URL of the file `sync` fetches ("" when there is
# nothing to download: Ventoy itself, Windows, removals).
add_finding() {
	findings="$(jq -c --arg id "$1" --arg have "$2" --arg want "$3" --arg action "$4" \
		--arg link "$5" --arg note "$6" --arg download "${7:-}" \
		'. + [{id: $id, have: $have, want: $want, action: $action, link: $link, note: $note,
			download: $download}]' \
		<<<"$findings")" || die "could not record finding for $1"
}

# stick_get <track> <field>: the field of an item on the stick, or "" when
# the item is absent.
stick_get() {
	jq -r --arg t "$1" --arg f "$2" '.isos[$t][$f] // ""' <<<"$stick"
}

# compare <track> <want> <link> <download>: report a missing or outdated item.
compare() {
	local track="$1" want="$2" link="$3" download="$4" have
	have="$(stick_get "$track" version)" || exit 1
	if [ -z "$have" ]; then
		add_finding "$track" "" "$want" add "$link" "not on the stick" "$download"
	elif older "$have" "$want"; then
		add_finding "$track" "$have" "$want" update "$link" "" "$download"
	fi
}

# The ISO file name Ubuntu publishes for <kind> (desktop|server) <version>.
ubuntu_file() {
	case "$1" in
	desktop) echo "ubuntu-$2-desktop-amd64.iso" ;;
	server) echo "ubuntu-$2-live-server-amd64.iso" ;;
	esac
}

check_ventoy() {
	local have want
	have="$(jq -er .ventoy <<<"$stick")" || die "stick.json has no .ventoy"
	want="$(nix eval --raw --inputs-from "$repo_root" nixpkgs#ventoy.version)" ||
		die "could not evaluate nixpkgs#ventoy.version"
	[[ "$want" =~ ^[0-9]+(\.[0-9]+)+$ ]] || die "unexpected nixpkgs ventoy version '$want'"
	if older "$have" "$want"; then
		add_finding ventoy "$have" "$want" update "https://github.com/ventoy/Ventoy/releases/tag/v$want" ""
	fi
}

check_fedora() {
	local releases variant pattern track newest link file version
	releases="$(fetch https://fedoraproject.org/releases.json)" || exit 1
	for variant in Workstation Server; do
		case "$variant" in
		Workstation)
			pattern='^Fedora-Workstation-Live-([0-9]+-[0-9.]+)\.x86_64\.iso$'
			track=fedora-workstation
			;;
		Server)
			pattern='^Fedora-Server-dvd-x86_64-([0-9]+-[0-9.]+)\.iso$'
			track=fedora-server
			;;
		esac
		# Pick the newest release first, then require its image to have the
		# expected name: filtering by name first would fall back to an older
		# release if a new one renamed its ISOs. Only numbered releases count;
		# betas carry a "Beta" version.
		newest="$(jq -r --arg v "$variant" '
			[.[] | select(.arch == "x86_64" and .variant == $v and (.version | test("^[0-9]+$")))
				| .version | tonumber] | max // ""' <<<"$releases")" ||
			die "could not parse fedoraproject.org/releases.json"
		[ -n "$newest" ] || die "no Fedora $variant x86_64 release in releases.json"
		link="$(jq -r --arg v "$variant" --arg n "$newest" --arg p "$pattern" '
			[.[] | select(.arch == "x86_64" and .variant == $v and .version == $n
				and (.link | split("/") | last | test($p))) | .link] | unique
			| if length == 1 then .[0] else "" end' <<<"$releases")" ||
			die "could not parse fedoraproject.org/releases.json"
		[ -n "$link" ] || die "Fedora $newest $variant has no single x86_64 ISO named like $pattern"
		file="${link##*/}"
		[[ "$file" =~ $pattern ]] || die "unexpected Fedora $variant file name '$file'"
		version="${BASH_REMATCH[1]}"
		compare "$track" "$version" "$link" "$link"
	done
}

check_ubuntu() {
	local meta lts interim kind track have
	meta="$(fetch https://changelogs.ubuntu.com/meta-release)" || exit 1
	# One "version<TAB>lts" line per supported release.
	local releases
	releases="$(awk '
		/^Dist:/ { v = ""; s = "" }
		/^Version:/ { v = $2; lts = ($3 == "LTS") ? "lts" : "interim" }
		/^Supported:/ { s = $2; if (v != "" && s == "1") print v "\t" lts }
	' <<<"$meta")"
	[ -n "$releases" ] || die "no supported releases in changelogs.ubuntu.com/meta-release"
	while IFS=$'\t' read -r v _; do
		[[ "$v" =~ ^[0-9]{2}\.(04|10)(\.[0-9]+)?$ ]] || die "unexpected Ubuntu version '$v'"
	done <<<"$releases"

	lts="$(awk -F'\t' '$2 == "lts" { print $1 }' <<<"$releases" | sort -V | tail -n 1)"
	interim="$(awk -F'\t' '$2 == "interim" { print $1 }' <<<"$releases" | sort -V | tail -n 1)"
	[ -n "$lts" ] || die "no supported Ubuntu LTS in meta-release"
	# The interim is only wanted while it is newer than the LTS release
	# (26.10 > 26.04, whatever the LTS point release).
	if [ -n "$interim" ] && ! older "$(cut -d. -f1-2 <<<"$lts")" "$interim"; then
		interim=""
	fi

	for kind in desktop server; do
		compare "ubuntu-$kind-lts" "$lts" "https://releases.ubuntu.com/$lts/" \
			"https://releases.ubuntu.com/$lts/$(ubuntu_file "$kind" "$lts")"
		track="ubuntu-$kind-interim"
		have="$(stick_get "$track" version)" || exit 1
		if [ -n "$interim" ]; then
			compare "$track" "$interim" "https://releases.ubuntu.com/$interim/" \
				"https://releases.ubuntu.com/$interim/$(ubuntu_file "$kind" "$interim")"
		elif [ -n "$have" ]; then
			add_finding "$track" "$have" "" remove "" "the newest Ubuntu release is the LTS"
		fi
	done
}

check_nixos() {
	local listing releases rel target file version have built release_of_have age_days now link
	local latest="" latest_file="" latest_url=""
	listing="$(fetch 'https://nix-releases.s3.amazonaws.com/?delimiter=/&prefix=nixos/')" || exit 1
	grep -q '<IsTruncated>false</IsTruncated>' <<<"$listing" ||
		die "the nix-releases bucket listing is truncated or no longer an S3 listing"
	releases="$(grep -oE '<Prefix>nixos/[0-9]{2}\.(05|11)/</Prefix>' <<<"$listing" |
		sed -E 's|<Prefix>nixos/||; s|/</Prefix>||' | sort -V)"
	[ -n "$releases" ] || die "no NixOS releases in the nix-releases bucket listing"

	# The release folder exists from the beta onwards, so the newest release
	# is the newest whose channel ISO is not a beta build.
	for rel in $(tac <<<"$releases"); do
		target="$(redirect_of "https://channels.nixos.org/nixos-$rel/latest-nixos-graphical-x86_64-linux.iso")" || exit 1
		file="${target##*/}"
		if [[ "$file" =~ ^nixos-graphical-${rel//./\\.}\.[0-9]+\.[0-9a-f]+-x86_64-linux\.iso$ ]]; then
			latest="$rel"
			latest_file="$file"
			latest_url="$target"
			break
		fi
		[[ "$file" =~ ^nixos-graphical-${rel//./\\.}beta[0-9]+\.[0-9a-f]+-x86_64-linux\.iso$ ]] ||
			die "unexpected NixOS $rel channel ISO '${target:-no redirect}'"
	done
	[ -n "$latest" ] || die "no released NixOS channel found"
	version="${latest_file#nixos-graphical-}"
	version="${version%-x86_64-linux.iso}"
	link="https://channels.nixos.org/nixos-$latest/latest-nixos-graphical-x86_64-linux.iso"

	have="$(stick_get nixos-graphical version)" || exit 1
	if [ -z "$have" ]; then
		add_finding nixos-graphical "" "$version" add "$link" "not on the stick" "$latest_url"
		return
	fi
	[[ "$have" =~ ^([0-9]{2}\.(05|11))\.[0-9]+\.[0-9a-f]+$ ]] ||
		die "unexpected nixos-graphical version '$have' in stick.json"
	release_of_have="${BASH_REMATCH[1]}"
	built="$(stick_get nixos-graphical built)" || exit 1
	[ -n "$built" ] || die "nixos-graphical in stick.json has no \"built\" date"
	built="$(date -u -d "$built" +%s)" || die "unparsable nixos-graphical built date"
	now="${VENTOY_STICK_NOW:-$(date -u +%s)}"
	age_days=$(((now - built) / 86400))

	if older "$release_of_have" "$latest"; then
		add_finding nixos-graphical "$have" "$version" update "$link" "NixOS $latest is out" "$latest_url"
	elif [ "$age_days" -gt "$nixos_max_age_days" ]; then
		# Only a newer build replaces it. If the channel still serves this
		# build (or an older one) there is nothing to install: copying it
		# again would not reset its age, and an older one is a downgrade.
		if older "$have" "$version"; then
			add_finding nixos-graphical "$have" "$version" update "$link" \
				"built $age_days days ago (limit $nixos_max_age_days)" "$latest_url"
		else
			add_finding nixos-graphical "$have" "$version" wait "$link" \
				"built $age_days days ago (limit $nixos_max_age_days); no newer build in the channel yet"
		fi
	fi
}

# "25H2 v2" -> "25H2 v2", "26H2" -> "26H2 v1": Microsoft's first refresh
# of a release is v2, so an unnumbered release is v1.
normalise_windows() {
	local release="${1%% (*}"
	[[ "$release" =~ ^([0-9]{2}H[12])( v([0-9]+))?$ ]] || return 1
	echo "${BASH_REMATCH[1]} v${BASH_REMATCH[3]:-1}"
}

check_windows() {
	local fido label want have
	fido="$(fetch https://raw.githubusercontent.com/pbatard/Fido/master/Fido.ps1)" || exit 1
	# The first release string after the Windows 11 header is the newest.
	label="$(awk '
		/@\("Windows 11", "windows11"\)/ { found = 1; next }
		found && /"/ { match($0, /"[^"]*"/); print substr($0, RSTART + 1, RLENGTH - 2); exit }
	' <<<"$fido")"
	[ -n "$label" ] || die "no Windows 11 release in Fido's release table"
	want="$(normalise_windows "$label")" || die "unexpected Windows 11 release label '$label' in Fido"

	have="$(stick_get windows11 version)" || exit 1
	local link="https://www.microsoft.com/software-download/windows11"
	if [ -z "$have" ]; then
		add_finding windows11 "" "$want" manual "$link" "not on the stick; download by hand"
		return
	fi
	# Two namings, two version forms. Win11_<release>_<Lang>_x64[_vN].iso
	# carries the release ("25H2 v2"); Windows11_Client_x64_<lang>_<build>.iso
	# (Microsoft's naming from 26H2) carries only the build ("26300.9457"),
	# which Fido's label also gives: "26H2 (Build 26300.9457 - 2026.09)".
	if [[ "$have" =~ ^[0-9]+\.[0-9]+$ ]]; then
		local build
		[[ "$label" =~ \(Build\ ([0-9]+\.[0-9]+)\  ]] ||
			die "no build number in Fido's Windows 11 label '$label'"
		build="${BASH_REMATCH[1]}"
		# A stick ahead of Fido (a build Fido has not listed yet) is fine.
		if older "$have" "$build"; then
			add_finding windows11 "$have" "$build ($want)" manual "$link" "download by hand"
		fi
		return
	fi
	have="$(normalise_windows "$have")" || die "unexpected windows11 version in stick.json"
	# A stick ahead of Fido (a refresh Fido has not listed yet) is fine.
	if older "$have" "$want"; then
		add_finding windows11 "$have" "$want" manual "$link" "download by hand"
	fi
}

# run_checks: compare $stick (a stick.json document) with upstream, leaving
# the result in $findings.
run_checks() {
	local known unknown
	known='["fedora-workstation","fedora-server","ubuntu-desktop-lts","ubuntu-server-lts",
		"ubuntu-desktop-interim","ubuntu-server-interim","nixos-graphical","windows11"]'
	unknown="$(jq -r --argjson k "$known" '(.isos // {} | keys) - $k | join(", ")' <<<"$stick")" ||
		die "could not read .isos"
	[ -z "$unknown" ] || die "unknown track(s): $unknown"

	findings="[]"
	check_ventoy
	check_fedora
	check_ubuntu
	check_nixos
	check_windows
}

summarise_findings() {
	jq -r '.[] | "  \(.id): \(if .have == "" then "-" else .have end) -> \(if .want == "" then "-" else .want end) (\(.action))\(if .note == "" then "" else "; \(.note)" end)"' \
		<<<"$findings" >&2
}

cmd_check() {
	local file="${1:-$repo_root/ventoy/stick.json}"
	[ -f "$file" ] || die "$file not found"
	stick="$(jq -e . "$file")" || die "$file is not valid JSON"

	run_checks
	summarise_findings
	[ "$(jq length <<<"$findings")" -gt 0 ] || echo "stick is up to date" >&2
	jq . <<<"$findings"
}

# ---------------------------------------------------------------------------
# sync: update the stick itself, then record it
# ---------------------------------------------------------------------------
#
# Reads the stick (found by the serial in the record), works out what is
# behind from what is ACTUALLY on it, downloads and verifies the new ISOs,
# upgrades Ventoy with this desktop's ventoy if it is behind, copies the ISOs
# over and checks them on the stick, deletes what they replace, then
# re-reads the stick and opens a PR updating stick.json. Nothing is written
# to the stick before every download has verified, nothing is installed
# before every copy has read back correctly, and nothing is deleted without
# asking (unless --yes).
#
# The record it compares with and updates is origin/main's, fetched at the
# start, not this checkout's: a checkout that is behind a merged record PR
# must neither lose that PR's metadata nor open a duplicate.
#
# Verification: Fedora's CHECKSUM files are clearsigned with the release key
# from https://fedoraproject.org/fedora.gpg; Ubuntu's SHA256SUMS are signed
# with the CD image key, fetched by its pinned fingerprint, and only that key
# is trusted; NixOS publishes a .sha256 next to each ISO (HTTPS only, no
# signature). Windows is never downloaded: copy it to the stick by hand and
# run sync, which records whatever Windows ISO it finds.
#
# Environment:
#   VENTOY_STAGING   download directory (default ~/.cache/ventoy-stick); also
#                    holds the lock and installed.json, the metadata of ISOs
#                    installed but not yet recorded
# Test hooks (scripts/tests/ventoy-stick-sync-test.sh):
#   VENTOY_STICK_TEST_ROOT   use <root>/data and <root>/efi as the stick's
#                            partitions instead of a real device; mounting is
#                            skipped and ventoy runs without sudo
#   VENTOY_STICK_UBUNTU_KEY  expected Ubuntu signing key fingerprint
#   VENTOY_STICK_TTY         where confirm() asks (default /dev/tty)
#   VENTOY_STICK_BY_ID       where the stick is looked up (default
#                            /dev/disk/by-id)
#   VENTOY_STICK_NOW         also fixes the "written" date

ubuntu_key_fpr="${VENTOY_STICK_UBUNTU_KEY:-843938DF228D22F7B3742BC0D94AA3F0EFE21092}"
yes=0
dry_run=0
ventoy_bin=""
staging=""
run_id="$(date -u +%Y%m%d%H%M%S)-$$"

say() {
	echo "==> $*" >&2
}

# Without --yes, asks on the terminal: the prompt is written to it and the
# answer read from it. No terminal counts as "no".
confirm() {
	local answer tty="${VENTOY_STICK_TTY:-/dev/tty}"
	[ "$yes" -eq 1 ] && return 0
	printf '%s [y/N] ' "$*" 2>/dev/null >>"$tty" || return 1
	{ read -r answer <"$tty"; } 2>/dev/null || return 1
	[[ "$answer" == [yY] || "$answer" == [yY][eE][sS] ]]
}

today() {
	date -u -d "@${VENTOY_STICK_NOW:-$(date -u +%s)}" +%F
}

# track_of_file <name>: "track<TAB>version" for an ISO file name this script
# knows, or nothing. Ubuntu YY.04 releases with an even YY are LTS.
track_of_file() {
	local f="$1"
	if [[ "$f" =~ ^Fedora-Workstation-Live-([0-9]+-[0-9.]+)\.x86_64\.iso$ ]]; then
		printf 'fedora-workstation\t%s\n' "${BASH_REMATCH[1]}"
	elif [[ "$f" =~ ^Fedora-Server-dvd-x86_64-([0-9]+-[0-9.]+)\.iso$ ]]; then
		printf 'fedora-server\t%s\n' "${BASH_REMATCH[1]}"
	elif [[ "$f" =~ ^ubuntu-(([0-9]{2})\.(04|10)(\.[0-9]+)?)-(desktop|live-server)-amd64\.iso$ ]]; then
		local v="${BASH_REMATCH[1]}" yy="${BASH_REMATCH[2]}" mm="${BASH_REMATCH[3]}" kind=desktop
		[ "${BASH_REMATCH[5]}" = desktop ] || kind=server
		if [ "$mm" = 04 ] && [ $((10#$yy % 2)) -eq 0 ]; then
			printf 'ubuntu-%s-lts\t%s\n' "$kind" "$v"
		else
			printf 'ubuntu-%s-interim\t%s\n' "$kind" "$v"
		fi
	elif [[ "$f" =~ ^nixos-graphical-([0-9]{2}\.(05|11)\.[0-9]+\.[0-9a-f]+)-x86_64-linux\.iso$ ]]; then
		printf 'nixos-graphical\t%s\n' "${BASH_REMATCH[1]}"
	elif [[ "$f" =~ ^Win11_([0-9]{2}H[12])_[A-Za-z]+_x64(_v([0-9]+))?\.iso$ ]]; then
		printf 'windows11\t%s v%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]:-1}"
	elif [[ "$f" =~ ^Windows11_Client_x64_[a-z]{2}-[a-z]{2}_([0-9]+)_([0-9]+)\.iso$ ]]; then
		# Microsoft's naming from 26H2 on: the build, not the release.
		printf 'windows11\t%s.%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
	fi
}

# The release date of a NixOS ISO, from releases.nixos.org's Last-Modified.
nixos_built() {
	local file="$1" ver rel url headers modified
	ver="${file#nixos-graphical-}"
	ver="${ver%-x86_64-linux.iso}"
	rel="$(cut -d. -f1-2 <<<"$ver")"
	url="https://releases.nixos.org/nixos/$rel/nixos-$ver/$file"
	headers="$(curl -fsSI --retry 3 "$url")" || die "could not look up $url"
	modified="$(sed -n 's/^[Ll]ast-[Mm]odified: *//p' <<<"$headers" | tr -d '\r')"
	[ -n "$modified" ] || die "no Last-Modified for $url"
	date -u -d "$modified" +%F || die "unparsable Last-Modified '$modified' for $url"
}

# --- cleanup ----------------------------------------------------------------
#
# Plain data, acted on by run_cleanup at exit: no command strings, no eval.

gnupg_home=""
cleanup_worktree=""
cleanup_branch=""
cleanup_dir=""
partials=() # this run's partial copies on the stick, by file name
unmount_data_on_exit=0

# partial_name <iso>: this run's partial copy of <iso> on the stick.
partial_name() {
	echo ".$1.$run_id.ventoy-sync.partial"
}

# Remove this run's partials, remounting the data partition first if a
# failed read-back remount left it unmounted. Never deletes through an
# unmounted path; if it cannot remount, the next run sweeps them.
remove_partials() {
	local mnt="$data_mnt" f
	if [ -z "${VENTOY_STICK_TEST_ROOT:-}" ]; then
		mnt="$(mountpoint_of "$data_part")"
		if [ -z "$mnt" ]; then
			udisksctl mount -b "$data_part" >/dev/null 2>&1
			mnt="$(mountpoint_of "$data_part")"
		fi
	fi
	if [ -z "$mnt" ] || [ ! -d "$mnt" ]; then
		echo "ventoy-stick: could not mount the stick to remove this run's partial copies; the next sync removes them" >&2
		return
	fi
	for f in "${partials[@]}"; do
		rm -f -- "$mnt/$(partial_name "$f")"
	done
}

run_cleanup() {
	[ -z "$gnupg_home" ] || rm -rf -- "$gnupg_home"
	[ ${#partials[@]} -eq 0 ] || remove_partials
	if [ -n "$cleanup_worktree" ]; then
		git -C "$repo_root" worktree remove --force -- "$cleanup_worktree" >/dev/null 2>&1
		git -C "$repo_root" branch -D -- "$cleanup_branch" >/dev/null 2>&1
	fi
	[ -z "$cleanup_dir" ] || rm -rf -- "$cleanup_dir"
	if [ "$unmount_data_on_exit" -eq 1 ]; then
		udisksctl unmount -b "$data_part" >/dev/null 2>&1
	fi
}
trap run_cleanup EXIT

# --- the stick --------------------------------------------------------------

stick_dev=""
data_part=""
efi_part=""
data_mnt=""

stick_locate() {
	local serial="$1" id
	if [ -n "${VENTOY_STICK_TEST_ROOT:-}" ]; then
		stick_dev="test-stick"
		data_mnt="$VENTOY_STICK_TEST_ROOT/data"
		return
	fi
	id="$(find "${VENTOY_STICK_BY_ID:-/dev/disk/by-id}" -maxdepth 1 -name "usb-*_${serial}-0:0" -print -quit 2>/dev/null)"
	[ -n "$id" ] || die "the stick (serial ${serial:0:16}...) is not plugged in"
	stick_dev="$(readlink -f "$id")" || die "could not resolve $id"
	data_part="$(lsblk -lnpo NAME,LABEL "$stick_dev" | awk '$2 == "Ventoy" { print $1 }')"
	efi_part="$(lsblk -lnpo NAME,LABEL "$stick_dev" | awk '$2 == "VTOYEFI" { print $1 }')"
	[ -n "$data_part" ] && [ -n "$efi_part" ] ||
		die "$stick_dev does not have the Ventoy and VTOYEFI partitions"
	say "stick: $stick_dev ($data_part, $efi_part)"
}

mountpoint_of() {
	findmnt -rn -o TARGET -S "$1" | head -n 1
}

# Mounts the data partition if it is not mounted already: read-only for a
# dry run, and then unmounted again on exit. A mount that was already there
# is left alone.
stick_mount_data() {
	[ -n "${VENTOY_STICK_TEST_ROOT:-}" ] && return
	data_mnt="$(mountpoint_of "$data_part")"
	if [ -z "$data_mnt" ]; then
		if [ "$dry_run" -eq 1 ]; then
			udisksctl mount -b "$data_part" -o ro >/dev/null || die "could not mount $data_part"
			unmount_data_on_exit=1
		else
			udisksctl mount -b "$data_part" >/dev/null || die "could not mount $data_part"
		fi
		data_mnt="$(mountpoint_of "$data_part")"
	fi
	[ -n "$data_mnt" ] || die "could not find where $data_part is mounted"
}

stick_unmount_all() {
	[ -n "${VENTOY_STICK_TEST_ROOT:-}" ] && return
	local part
	for part in "$data_part" "$efi_part"; do
		if [ -n "$(mountpoint_of "$part")" ]; then
			udisksctl unmount -b "$part" >/dev/null || die "could not unmount $part"
		fi
	done
	data_mnt=""
}

# The Ventoy version installed on the stick, from VTOYEFI's grub.cfg.
stick_ventoy_version() {
	local efi_mnt cfg version mounted=0
	if [ -n "${VENTOY_STICK_TEST_ROOT:-}" ]; then
		efi_mnt="$VENTOY_STICK_TEST_ROOT/efi"
	else
		efi_mnt="$(mountpoint_of "$efi_part")"
		if [ -z "$efi_mnt" ]; then
			udisksctl mount -b "$efi_part" -o ro >/dev/null || die "could not mount $efi_part"
			mounted=1
			efi_mnt="$(mountpoint_of "$efi_part")"
		fi
	fi
	cfg="$efi_mnt/grub/grub.cfg"
	version="$(sed -n 's/.*VENTOY_VERSION="\([0-9.]*\)".*/\1/p' "$cfg" 2>/dev/null | head -n 1)"
	[ "$mounted" -eq 0 ] || udisksctl unmount -b "$efi_part" >/dev/null || die "could not unmount $efi_part"
	[[ "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || die "no VENTOY_VERSION in $cfg"
	echo "$version"
}

# installed.json in the staging directory: sha256 / written for ISOs this
# tool installed, kept until a record carrying them is published, so a run
# whose recording failed does not lose them. An entry is only used while the
# file on the stick still has the size and mtime it had when installed.
pending_file() {
	echo "$staging/installed.json"
}

pending_get() {
	local file="$1" path="$2" size mtime
	[ -f "$(pending_file)" ] || return 0
	size="$(stat -c %s "$path")" || return 0
	mtime="$(stat -c %Y "$path")" || return 0
	jq -c --arg f "$file" --argjson s "$size" --argjson m "$mtime" \
		'.[$f] // empty | select(.size == $s and .mtime == $m) | {sha256, written}' "$(pending_file)"
}

pending_add() {
	local file="$1" path="$2" sha="$3" size mtime tmp
	size="$(stat -c %s "$path")" || die "could not stat $path"
	mtime="$(stat -c %Y "$path")" || die "could not stat $path"
	local current='{}'
	if [ -f "$(pending_file)" ]; then
		current="$(cat "$(pending_file)")" || die "could not read $(pending_file)"
	fi
	tmp="$(mktemp)" || die "could not record $file as installed"
	if ! jq --arg f "$file" --arg h "$sha" --arg d "$(today)" --argjson s "$size" --argjson m "$mtime" \
		'.[$f] = {sha256: $h, written: $d, size: $s, mtime: $m}' <<<"$current" >"$tmp" ||
		! mv "$tmp" "$(pending_file)"; then
		die "could not record $file as installed"
	fi
}

# Forget pending entries that origin/main's record now carries. Done against
# the base at the start of a run, not after opening a PR: until that PR
# merges, a rerun still needs them.
pending_prune() {
	local record="$1" tmp
	[ -f "$(pending_file)" ] || return 0
	tmp="$(mktemp)" || return 0
	jq --argjson r "$record" '
		[$r.isos[] | select(.sha256 != null) | .file] as $done
		| with_entries(select(.key as $k | $done | index($k) | not))' "$(pending_file)" >"$tmp" &&
		mv "$tmp" "$(pending_file)"
}

# stick_read <base record>: read the stick into $stick_record, a stick.json
# document. For files the base record already describes, its sha256 /
# written / built carry over; otherwise installed.json may supply sha256 /
# written, and a NixOS ISO has its build date looked up. Where two files
# claim one track, the newest is recorded and the others go to $superseded
# for the caller to offer for deletion; ISOs this script does not know go to
# $unknown_files. A scan that fails is an error, never an empty stick.
#
# Runs in the calling shell (not via $(...)) because it fills arrays.
stick_record=""
superseded=()
unknown_files=()
stick_read() {
	local base="$1" ventoy entries="" f tv track version isos="{}" item built best listing extra rows pick aside
	superseded=()
	unknown_files=()
	ventoy="$(stick_ventoy_version)" || exit 1

	listing="$(mktemp)" || die "could not create a temporary file"
	if ! find "$data_mnt" -maxdepth 1 -type f -iname '*.iso' -print0 >"$listing"; then
		rm -f "$listing"
		die "could not list the ISOs on the stick ($data_mnt)"
	fi
	while IFS= read -r -d '' f; do
		f="${f##*/}"
		tv="$(track_of_file "$f")"
		if [ -z "$tv" ]; then
			unknown_files+=("$f")
			continue
		fi
		entries+="$tv"$'\t'"$f"$'\n'
	done <"$listing"
	rm -f "$listing"

	while IFS= read -r track; do
		[ -n "$track" ] || continue
		# Newest version of this track wins; the version is the whole first
		# field ("26H2 v10"), compared as a version.
		rows="$(awk -F'\t' -v t="$track" '$1 == t { print $2 "\t" $3 }' <<<"$entries")"
		pick="$rows"
		aside=""
		# Windows comes in two namings with versions that do not compare:
		# releases ("26H2 v2") and builds ("26300.9457"), and sort -V would
		# put any build above any release. With both on the stick, neither
		# supersedes the other: the build-named one (Microsoft's current
		# naming) is recorded, the newest release-named one is kept aside,
		# and deleting whichever is older is left to you.
		if [ "$track" = windows11 ] &&
			grep -qE "^[0-9]+\.[0-9]+"$'\t' <<<"$rows" && grep -qvE "^[0-9]+\.[0-9]+"$'\t' <<<"$rows"; then
			pick="$(grep -E "^[0-9]+\.[0-9]+"$'\t' <<<"$rows")"
			aside="$(grep -vE "^[0-9]+\.[0-9]+"$'\t' <<<"$rows" | sort -t $'\t' -k1,1V | tail -n 1 | cut -f2)"
		fi
		best="$(sort -t $'\t' -k1,1V <<<"$pick" | tail -n 1)"
		version="${best%%$'\t'*}"
		f="${best#*$'\t'}"
		if [ -n "$aside" ]; then
			say "windows11: $f and $aside use different namings whose order is unknown; recording $f and keeping both -- delete the older one by hand"
		fi
		while IFS=$'\t' read -r _ other; do
			[ "$other" = "$f" ] || [ "$other" = "$aside" ] || superseded+=("$other")
		done <<<"$rows"

		item="$(jq -c --arg t "$track" --arg f "$f" '.isos[$t] // {} | select(.file == $f)' <<<"$base")" ||
			die "could not read the base record"
		[ -n "$item" ] || item="{}"
		if [ "$(jq -r '.sha256 // ""' <<<"$item")" = "" ]; then
			extra="$(pending_get "$f" "$data_mnt/$f")"
			[ -z "$extra" ] || item="$(jq -c --argjson e "$extra" '. + $e' <<<"$item")"
		fi
		if [ "$track" = nixos-graphical ]; then
			built="$(jq -r '.built // ""' <<<"$item")"
			[ -n "$built" ] || built="$(nixos_built "$f")" || exit 1
			item="$(jq -c --arg b "$built" '.built = $b' <<<"$item")"
		fi
		isos="$(jq -c --arg t "$track" --arg v "$version" --arg f "$f" --argjson p "$item" \
			'.[$t] = ({version: $v, file: $f} + ($p | del(.version, .file)))' <<<"$isos")" ||
			die "could not build the stick record"
	done < <(cut -f1 <<<"$entries" | sort -u)

	stick_record="$(jq -n --arg s "$(jq -r .serial <<<"$base")" --arg v "$ventoy" --argjson i "$isos" \
		'{serial: $s, ventoy: $v, isos: ($i | to_entries | sort_by(.key) | from_entries)}')" ||
		die "could not build the stick record"
}

# --- downloads --------------------------------------------------------------

# A throwaway GnuPG home holding only the keys fetched for this run; created
# by cmd_sync (in the main shell, so every subshell sees it).
gpg_tmp() {
	GNUPGHOME="$gnupg_home" "$@"
}

# expected_sha256 <track> <download url>: the SHA-256 the publisher signed
# for that file, or die.
expected_sha256() {
	local track="$1" url="$2" file dir keyring sums name hash dir_key
	file="${url##*/}"
	dir="${url%/*}"
	dir_key="$(printf '%s' "$dir" | sha256sum | cut -c1-16)"
	case "$track" in
	fedora-*)
		local ver kind
		ver="$(track_of_file "$file" | cut -f2)"
		[ -n "$ver" ] || die "no Fedora version in $file"
		kind=Workstation
		[ "$track" = fedora-server ] && kind=Server
		keyring="$gnupg_home/fedora.gpg"
		fetch https://fedoraproject.org/fedora.gpg | gpg_tmp gpg --dearmor >"$keyring" ||
			die "could not load Fedora's signing keys"
		sums="$(fetch "$dir/Fedora-$kind-$ver-x86_64-CHECKSUM" |
			gpg_tmp gpgv --keyring "$keyring" --output - 2>/dev/null)" ||
			die "Fedora's CHECKSUM for $file is not correctly signed"
		hash="$(sed -n "s/^SHA256 ($file) = \([0-9a-f]\{64\}\)$/\1/p" <<<"$sums")"
		;;
	ubuntu-*)
		# Only the pinned key is trusted: import whatever the keyserver
		# returns, then export just that fingerprint for gpgv, so any other
		# key in the response cannot vouch for anything.
		keyring="$gnupg_home/ubuntu.gpg"
		fetch "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x$ubuntu_key_fpr" |
			gpg_tmp gpg --batch --quiet --import 2>/dev/null ||
			die "could not load Ubuntu's signing key"
		gpg_tmp gpg --batch --export "$ubuntu_key_fpr" >"$keyring" 2>/dev/null
		[ "$(gpg_tmp gpg --show-keys --with-colons "$keyring" 2>/dev/null | awk -F: '$1 == "pub" { n++ } END { print n + 0 }')" = 1 ] &&
			[ "$(gpg_tmp gpg --show-keys --with-colons "$keyring" 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')" = "$ubuntu_key_fpr" ] ||
			die "the keyserver did not return key $ubuntu_key_fpr"
		# Verify the exact bytes served, then parse those same bytes.
		sums="$gnupg_home/SHA256SUMS.$dir_key"
		fetch "$dir/SHA256SUMS" >"$sums" || exit 1
		fetch "$dir/SHA256SUMS.gpg" >"$sums.gpg" || exit 1
		gpg_tmp gpgv --keyring "$keyring" "$sums.gpg" "$sums" 2>/dev/null ||
			die "Ubuntu's SHA256SUMS in $dir is not correctly signed"
		hash="$(awk -v f="*$file" '$2 == f { print $1 }' "$sums")"
		;;
	nixos-graphical)
		sums="$(fetch "$url.sha256")" || exit 1
		name="$(awk '{ print $2 }' <<<"$sums")"
		[ "$name" = "$file" ] || die "$url.sha256 is for '$name'"
		hash="$(awk '{ print $1 }' <<<"$sums")"
		;;
	*) die "no download verification for $track" ;;
	esac
	[[ "$hash" =~ ^[0-9a-f]{64}$ ]] || die "no SHA-256 for $file in the signed list"
	echo "$hash"
}

# download_verified <track> <url>: the file, checked against the signed
# hash, at $staging/<name>. A finished, matching file is reused; a partial
# one is resumed.
download_verified() {
	local track="$1" url="$2" file want got
	file="${url##*/}"
	want="$(expected_sha256 "$track" "$url")" || exit 1
	if [ -f "$staging/$file" ] && [ "$(sha256sum "$staging/$file" | cut -d' ' -f1)" = "$want" ]; then
		say "$file: already downloaded and verified"
		echo "$want"
		return
	fi
	say "downloading $file"
	curl -fL --retry 3 -C - -o "$staging/$file.part" "$url" >&2 || die "could not download $url"
	got="$(sha256sum "$staging/$file.part" | cut -d' ' -f1)"
	if [ "$got" != "$want" ]; then
		rm -f "$staging/$file.part"
		die "$file does not match its signed SHA-256 (got $got, want $want)"
	fi
	mv "$staging/$file.part" "$staging/$file" || die "could not finish $file"
	say "$file: verified"
	echo "$want"
}

# --- recording --------------------------------------------------------------

base_ref=""

# open_record_pr <new stick.json>: commit it on a branch from $base_ref (the
# origin/main the run started from) in a throwaway worktree -- the checkout
# you are in is left alone -- push, and open a PR.
open_record_pr() {
	local new="$1" changes
	cleanup_branch="ventoy-stick-$run_id"
	cleanup_dir="$(mktemp -d)" || die "could not create a worktree directory"
	git -C "$repo_root" worktree add -q -b "$cleanup_branch" "$cleanup_dir/nixos" "$base_ref" ||
		die "could not create a worktree"
	cleanup_worktree="$cleanup_dir/nixos"
	local wt="$cleanup_worktree"

	jq . <<<"$new" >"$wt/ventoy/stick.json" || die "could not write stick.json"
	# The pre-commit hook needs the generated config, which is not tracked.
	if [ -e "$repo_root/.pre-commit-config.yaml" ]; then
		ln -s "$(readlink -f "$repo_root/.pre-commit-config.yaml")" "$wt/.pre-commit-config.yaml"
	fi
	changes="$(jq -rn --argjson old "$(git -C "$wt" show HEAD:ventoy/stick.json)" --argjson new "$new" '
		def v($d; $k): if $k == "ventoy" then $d.ventoy else ($d.isos[$k].version // "-") end;
		(["ventoy"] + ((($old.isos | keys) + ($new.isos | keys)) | unique))
		| map(select(v($old; .) != v($new; .)))
		| map("| `\(.)` | \(v($old; .)) | \(v($new; .)) |") | .[]')"
	[ -n "$changes" ] || changes="| (metadata only) | | |"

	git -C "$wt" add ventoy/stick.json
	if ! git -C "$wt" commit -q -m "chore(ventoy): record the stick after a sync"; then
		# A formatting hook may have rewritten the file: take its version once.
		git -C "$wt" add ventoy/stick.json
		git -C "$wt" commit -q -m "chore(ventoy): record the stick after a sync" ||
			die "could not commit stick.json (see the hook output above)"
	fi
	git -C "$wt" push -q -u origin "$cleanup_branch" || die "could not push $cleanup_branch"
	# shellcheck disable=SC2016 # backticks are Markdown
	(cd "$wt" && gh pr create --base main --head "$cleanup_branch" \
		--title "chore(ventoy): record the stick after a sync" \
		--body "$(printf 'Written by `scripts/ventoy-stick.sh sync` after updating the stick.\n\n| Item | Was | Now |\n| ---- | --- | --- |\n%s\n' "$changes")") ||
		die "could not open the PR (branch $cleanup_branch is pushed)"
}

cmd_sync() {
	local base serial observed f item track url want n
	while [ $# -gt 0 ]; do
		case "$1" in
		--dry-run) dry_run=1 ;;
		--yes) yes=1 ;;
		*) die "usage: ventoy-stick.sh sync [--dry-run] [--yes]" ;;
		esac
		shift
	done

	local tool missing=()
	for tool in curl jq gpg gpgv sha256sum git gh df find flock stat; do
		command -v "$tool" >/dev/null || missing+=("$tool")
	done
	if [ -z "${VENTOY_STICK_TEST_ROOT:-}" ]; then
		for tool in udisksctl lsblk findmnt sudo; do
			command -v "$tool" >/dev/null || missing+=("$tool")
		done
	fi
	# Resolved once and used for both the version check and the upgrade:
	# `sudo ventoy` would search sudo's secure_path, which does not include
	# the per-user profile that provides it.
	ventoy_bin="$(command -v ventoy)" || missing+=(ventoy)
	[ ${#missing[@]} -eq 0 ] || die "missing tools: ${missing[*]}"
	[ "$dry_run" -eq 1 ] || gh auth status >/dev/null 2>&1 || die "gh is not logged in (gh auth login)"

	# Run from a git hook (or any caller exporting them), GIT_INDEX_FILE and
	# friends would point the recording worktree's git at the wrong repo.
	# shellcheck disable=SC2046 # a list of variable names
	unset $(git rev-parse --local-env-vars)

	staging="${VENTOY_STAGING:-${XDG_CACHE_HOME:-$HOME/.cache}/ventoy-stick}"
	mkdir -p "$staging" || die "could not create $staging"
	if [ "$dry_run" -eq 0 ]; then
		exec 9>"$staging/.lock" || die "could not open $staging/.lock"
		flock -n 9 || die "another ventoy-stick sync is running"
	fi

	# The record this run compares with and builds on: origin/main's.
	git -C "$repo_root" fetch -q origin main || die "could not fetch origin/main"
	base_ref="$(git -C "$repo_root" rev-parse origin/main)" || die "no origin/main"
	base="$(git -C "$repo_root" show "$base_ref:ventoy/stick.json" | jq -e .)" ||
		die "origin/main has no valid ventoy/stick.json"
	serial="$(jq -er .serial <<<"$base")" || die "the record has no serial"
	[ "$dry_run" -eq 1 ] || pending_prune "$base"

	stick_locate "$serial"
	stick_mount_data

	# Partial copies left by a run that could not clean up (see
	# remove_partials). A lock holder would be the only other writer.
	if [ "$dry_run" -eq 0 ]; then
		while IFS= read -r -d '' f; do
			say "removing a partial copy left by an earlier run: ${f##*/}"
			rm -f -- "$f" || die "could not remove $f"
		done < <(find "$data_mnt" -maxdepth 1 -type f -name '.*.ventoy-sync.partial' -print0)
	fi

	stick_read "$base"
	observed="$stick_record"
	for f in "${unknown_files[@]}"; do say "not tracked, left alone: $f"; done
	local shape='{ventoy, isos: (.isos | map_values({version, file}))}'
	if [ "$(jq -S "$shape" <<<"$observed")" != "$(jq -S "$shape" <<<"$base")" ]; then
		say "note: the stick does not match the record on origin/main; going by the stick"
	fi

	stick="$observed"
	run_checks
	if [ "$(jq length <<<"$findings")" -eq 0 ] && [ ${#superseded[@]} -eq 0 ]; then
		say "nothing to update"
	else
		say "plan:"
		summarise_findings
		for f in "${superseded[@]}"; do echo "  delete superseded: $f" >&2; done
	fi
	if [ "$dry_run" -eq 1 ]; then
		say "dry run: nothing downloaded, written or recorded"
		return
	fi

	jq -r '.[] | select(.action == "manual") | "\(.id): \(.want) must be downloaded by hand: \(.link). Copy it to the stick and run sync again to record it."' \
		<<<"$findings" >&2

	# `ventoy -u` installs the version this desktop has, which lags the
	# repo's pin until the desktop is rebuilt. Find out before downloading.
	want="$(jq -r '.[] | select(.id == "ventoy") | .want' <<<"$findings")"
	if [ -n "$want" ]; then
		local installed
		installed="$(cat "$(dirname "$(readlink -f "$ventoy_bin")")/../share/ventoy/ventoy/version" 2>/dev/null)"
		[ "$installed" = "$want" ] ||
			die "this desktop has Ventoy ${installed:-unknown}, not $want: rebuild it first (nothing was changed)"
	fi

	# 1. Download and verify everything before touching the stick.
	gnupg_home="$(mktemp -d)" || die "could not create a GnuPG home"
	chmod 700 "$gnupg_home"
	local -a new_tracks=() new_files=() new_hashes=() replaced=()
	while IFS= read -r item; do
		[ -n "$item" ] || continue
		track="$(jq -r .id <<<"$item")"
		url="$(jq -r .download <<<"$item")"
		[ -n "$url" ] || die "no download URL for $track"
		want="$(download_verified "$track" "$url")" || exit 1
		new_tracks+=("$track")
		new_files+=("${url##*/}")
		new_hashes+=("$want")
		f="$(stick_get "$track" file)" || exit 1
		[ -z "$f" ] || replaced+=("$f")
	done < <(jq -c '.[] | select(.action == "update" or .action == "add") | select(.id != "ventoy")' <<<"$findings")
	while IFS= read -r track; do
		[ -n "$track" ] || continue
		f="$(stick_get "$track" file)" || exit 1
		[ -z "$f" ] || replaced+=("$f")
	done < <(jq -r '.[] | select(.action == "remove") | .id' <<<"$findings")
	replaced+=("${superseded[@]}")
	# Never offer to delete a file this run is installing.
	local -a keep=()
	for f in "${replaced[@]}"; do
		[[ " ${new_files[*]} " == *" $f "* ]] || keep+=("$f")
	done
	replaced=("${keep[@]}")

	# 2. Ventoy itself.
	want="$(jq -r '.[] | select(.id == "ventoy") | .want' <<<"$findings")"
	if [ -n "$want" ]; then
		local have
		have="$(jq -r .ventoy <<<"$observed")"
		say "Ventoy $have -> $want: unmounting the stick and running ventoy -u (answer its prompt)"
		stick_unmount_all
		if [ -n "${VENTOY_STICK_TEST_ROOT:-}" ]; then
			"$ventoy_bin" -u "$stick_dev" || die "ventoy -u failed"
		else
			sudo "$ventoy_bin" -u "$stick_dev" || die "ventoy -u failed"
		fi
		have="$(stick_ventoy_version)" || exit 1
		[ "$have" = "$want" ] || die "the stick still has Ventoy $have, not $want (upgrade declined or failed)"
		say "Ventoy is now $have"
		stick_mount_data
	fi

	# 3. Copy, verify on the stick, install, delete what is replaced.
	if [ ${#new_files[@]} -gt 0 ]; then
		local need=0 free freeable=0 size
		for n in "${!new_files[@]}"; do
			size="$(stat -c %s "$staging/${new_files[$n]}")" || die "could not stat ${new_files[$n]}"
			need=$((need + size))
		done
		for f in "${replaced[@]}"; do
			[ -f "$data_mnt/$f" ] || continue
			size="$(stat -c %s "$data_mnt/$f")" || die "could not stat $f"
			freeable=$((freeable + size))
		done
		free="$(df --output=avail -B1 "$data_mnt" | tail -n 1 | tr -d ' ')" || die "could not read free space on the stick"
		if [ "$free" -lt "$need" ]; then
			[ $((free + freeable)) -ge "$need" ] ||
				die "not enough space on the stick: need $need bytes, $free free, $freeable freeable"
			say "not enough space to copy before deleting; these must go first:"
			printf '  %s\n' "${replaced[@]}" >&2
			confirm "Delete them now?" || die "stopped: nothing copied"
			for f in "${replaced[@]}"; do rm -f -- "$data_mnt/$f" || die "could not delete $f"; done
			replaced=()
		fi
		# This run's own partial names (no other run can write them: the
		# lock is held), removed at exit unless installed.
		partials=("${new_files[@]}")
		for f in "${new_files[@]}"; do
			say "copying $f to the stick"
			cp -- "$staging/$f" "$data_mnt/$(partial_name "$f")" || die "could not copy $f"
		done
		sync
		# Remount so the read-back comes from the stick, not the page cache.
		if [ -z "${VENTOY_STICK_TEST_ROOT:-}" ]; then
			stick_unmount_all
			stick_mount_data
		fi
		for n in "${!new_files[@]}"; do
			f="${new_files[$n]}"
			say "verifying $f on the stick"
			if [ "$(sha256sum "$data_mnt/$(partial_name "$f")" | cut -d' ' -f1)" != "${new_hashes[$n]}" ]; then
				die "$f read back from the stick does not match; nothing from this run was installed"
			fi
		done
		# Install only once every copy has verified, and remember what was
		# installed until a record carrying it is published.
		for n in "${!new_files[@]}"; do
			f="${new_files[$n]}"
			mv -- "$data_mnt/$(partial_name "$f")" "$data_mnt/$f" || die "could not rename $f into place"
			pending_add "$f" "$data_mnt/$f" "${new_hashes[$n]}"
		done
		partials=()
	fi
	if [ ${#replaced[@]} -gt 0 ]; then
		say "replaced or no longer wanted:"
		printf '  %s\n' "${replaced[@]}" >&2
		if confirm "Delete them from the stick?"; then
			for f in "${replaced[@]}"; do rm -f -- "$data_mnt/$f" || die "could not delete $f"; done
		else
			say "kept; they will be offered again next time"
		fi
	fi
	sync

	# 4. Record what is on the stick now, against origin/main's record.
	local final
	stick_read "$base"
	final="$stick_record"
	if [ "$(jq -S . <<<"$final")" = "$(jq -S . <<<"$base")" ]; then
		say "the record on origin/main already matches the stick; no PR needed"
		return
	fi
	open_record_pr "$final"
}

case "${1:-}" in
check)
	shift
	cmd_check "$@"
	;;
sync)
	shift
	cmd_sync "$@"
	;;
*)
	die "usage: ventoy-stick.sh check [stick.json] | sync [--dry-run] [--yes]"
	;;
esac
