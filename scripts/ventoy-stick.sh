#!/usr/bin/env bash
#
# ventoy-stick.sh -- keep track of what is on the Ventoy USB stick and whether
# it is out of date.
#
# ventoy/stick.json records what is on the stick. It is written by whoever
# last updated the stick (by hand for now), never guessed. This script
# compares it with upstream and reports what to update.
#
# USAGE
#
#   ventoy-stick.sh check [stick.json]
#
#   Prints a JSON array of findings on stdout, one per item that needs
#   attention (empty when the stick is current), and a summary on stderr.
#   Each finding: {id, have, want, action, link, note}, where action is
#   "update", "add", "remove", or "manual" (an update that cannot be
#   downloaded automatically).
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
add_finding() {
	findings="$(jq -c --arg id "$1" --arg have "$2" --arg want "$3" --arg action "$4" \
		--arg link "$5" --arg note "$6" \
		'. + [{id: $id, have: $have, want: $want, action: $action, link: $link, note: $note}]' \
		<<<"$findings")" || die "could not record finding for $1"
}

# stick_get <track> <field>: the field of an item on the stick, or "" when
# the item is absent.
stick_get() {
	jq -r --arg t "$1" --arg f "$2" '.isos[$t][$f] // ""' <<<"$stick"
}

# compare <track> <want> <link> [action]: report a missing or outdated item.
compare() {
	local track="$1" want="$2" link="$3" action="${4:-update}" have
	have="$(stick_get "$track" version)" || exit 1
	if [ -z "$have" ]; then
		add_finding "$track" "" "$want" add "$link" "not on the stick"
	elif older "$have" "$want"; then
		add_finding "$track" "$have" "$want" "$action" "$link" ""
	fi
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
		compare "$track" "$version" "$link"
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
		compare "ubuntu-$kind-lts" "$lts" "https://releases.ubuntu.com/$lts/"
		track="ubuntu-$kind-interim"
		have="$(stick_get "$track" version)" || exit 1
		if [ -n "$interim" ]; then
			compare "$track" "$interim" "https://releases.ubuntu.com/$interim/"
		elif [ -n "$have" ]; then
			add_finding "$track" "$have" "" remove "" "the newest Ubuntu release is the LTS"
		fi
	done
}

check_nixos() {
	local listing releases rel target file version have built release_of_have age_days now link
	local latest="" latest_file=""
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
		add_finding nixos-graphical "" "$version" add "$link" "not on the stick"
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
		add_finding nixos-graphical "$have" "$version" update "$link" "NixOS $latest is out"
	elif [ "$age_days" -gt "$nixos_max_age_days" ]; then
		add_finding nixos-graphical "$have" "$version" update "$link" \
			"built $age_days days ago (limit $nixos_max_age_days)"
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
	have="$(normalise_windows "$have")" || die "unexpected windows11 version in stick.json"
	# A stick ahead of Fido (a refresh Fido has not listed yet) is fine.
	if older "$have" "$want"; then
		add_finding windows11 "$have" "$want" manual "$link" "download by hand"
	fi
}

cmd_check() {
	local file="${1:-$repo_root/ventoy/stick.json}" known unknown
	[ -f "$file" ] || die "$file not found"
	stick="$(jq -e . "$file")" || die "$file is not valid JSON"

	known='["fedora-workstation","fedora-server","ubuntu-desktop-lts","ubuntu-server-lts",
		"ubuntu-desktop-interim","ubuntu-server-interim","nixos-graphical","windows11"]'
	unknown="$(jq -r --argjson k "$known" '(.isos // {} | keys) - $k | join(", ")' <<<"$stick")" ||
		die "could not read .isos from $file"
	[ -z "$unknown" ] || die "unknown track(s) in $file: $unknown"

	check_ventoy
	check_fedora
	check_ubuntu
	check_nixos
	check_windows

	jq -r '.[] | "\(.id): \(if .have == "" then "-" else .have end) -> \(if .want == "" then "-" else .want end) (\(.action))"' \
		<<<"$findings" >&2
	[ "$(jq length <<<"$findings")" -gt 0 ] || echo "stick is up to date" >&2
	jq . <<<"$findings"
}

case "${1:-}" in
check)
	shift
	cmd_check "$@"
	;;
*)
	die "usage: ventoy-stick.sh check [stick.json]"
	;;
esac
