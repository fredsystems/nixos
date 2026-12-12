#!/usr/bin/env bash
#
# update-g5a.sh -- re-pin overlays/g5a.json to the latest g5a release.
#
# The version comes from upstream's latest GitHub release (tags look like
# `g5a-vX.Y.Z`). The source hash is prefetched directly; the Go module
# vendorHash can only be learned by building the package's goModules
# derivation with an empty hash and reading the hash Nix reports, so that
# build runs against this flake (Daytona's pkgs, which carry the overlay).
#
# Requires curl, jq and nix on PATH. GH_TOKEN, when set, is sent to the
# GitHub API to avoid the anonymous rate limit.
#
# EXIT CODES
#
#   0  already up to date, nothing written
#   2  pin file was updated
#   1  error (the pin file is left unchanged, also on INT/TERM/HUP)

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pin_file="${repo_root}/overlays/g5a.json"
api_url="https://api.github.com/repos/gengwg/g5a/releases/latest"
modules_attr="${repo_root}#nixosConfigurations.Daytona.pkgs.g5a.goModules"

die() {
	echo "update-g5a: $*" >&2
	exit 1
}

[ -f "$pin_file" ] || die "$pin_file not found"

curl_args=(-fsSL -H "Accept: application/vnd.github+json")
if [ -n "${GH_TOKEN:-}" ]; then
	curl_args+=(-H "Authorization: Bearer ${GH_TOKEN}")
fi

release="$(curl "${curl_args[@]}" "$api_url")" || die "could not query $api_url"

tag="$(jq -er '.tag_name' <<<"$release")" || die "no tag_name in release response"
# The tag is spliced into a flake ref, so refuse anything unexpected.
[[ "$tag" =~ ^g5a-v([0-9]+\.[0-9]+\.[0-9]+)$ ]] || die "unexpected tag: $tag"
version="${BASH_REMATCH[1]}"

current_version="$(jq -er .version "$pin_file")" || die "could not read version from $pin_file"
current_vendor_hash="$(jq -r '.vendorHash // ""' "$pin_file")" || die "could not read vendorHash from $pin_file"

echo "pinned: $current_version"
echo "latest: $version"

# An empty vendorHash is the provisional pin written below. Finding one means
# an earlier run died mid-update, so recompute rather than calling it current.
if [ "$current_version" = "$version" ] && [ -n "$current_vendor_hash" ]; then
	echo "already up to date"
	exit 0
fi

echo "prefetching source for $tag..."
hash="$(nix flake prefetch --json "github:gengwg/g5a/${tag}" | jq -er .hash)" ||
	die "could not prefetch github:gengwg/g5a/${tag}"

# From here on the pin file is rewritten, so any exit other than the final
# success puts the original back -- including a signal mid-build.
# The trap restores from this, so an unreadable pin must stop here: an empty
# $original would be written back over the real pin on any later exit.
original="$(cat "$pin_file")" || die "could not read $pin_file"
committed=0
trap '[ "$committed" = 1 ] || printf "%s\n" "$original" >"$pin_file"' EXIT
trap 'exit 1' INT TERM HUP

write_pin() {
	local tmp
	tmp="$(mktemp)" || return 1
	jq -n --arg version "$version" --arg hash "$hash" --arg vendorHash "$1" \
		'{version: $version, hash: $hash, vendorHash: $vendorHash}' >"$tmp" &&
		mv "$tmp" "$pin_file"
}

# An empty vendorHash makes the fixed-output goModules build fail and report
# the real hash as "got: sha256-...".
write_pin "" || die "could not write $pin_file"

echo "computing vendorHash..."
build_log="$(nix build "$modules_attr" --no-link 2>&1)"
vendor_hash="$(grep -oE 'got: +sha256-[A-Za-z0-9+/=]+' <<<"$build_log" | awk '{print $2}' | tail -n1)"
if [ -z "$vendor_hash" ]; then
	printf '%s\n' "$build_log" >&2
	die "could not determine vendorHash (see build log above)"
fi

write_pin "$vendor_hash" || die "could not write $pin_file"
committed=1

echo "updated to $version (src $hash, vendor $vendor_hash)"
exit 2
