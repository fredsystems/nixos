#!/usr/bin/env bash
#
# update-ha-component.sh COMPONENT -- re-pin one of corehub's packaged Home
# Assistant custom integrations
# (hosts/linux/corehub/home-automation/COMPONENT/pin.json) to the latest
# GitHub release of the repo its pin names.
#
# The hash is the fetchFromGitHub (NAR) hash of the release tag's source,
# from `nix flake prefetch`. A pin with an `asset` field (a release asset file
# name, e.g. myq's "myq.zip") is instead hashed as fetchzip would: the NAR
# hash of the unpacked asset, from `nix store prefetch-file --unpack`. Run by .github/workflows/update-ha-components.yaml,
# which proves the build and opens a PR for review.
#
# The tag is "v<version>" unless the pin's `tagPrefix` says otherwise (it is
# "" for anker_solix, whose releases are tagged with the bare version).
#
# THE PIN ALSO CARRIES THE RELEASE'S PYTHON REQUIREMENTS
#
# A release can change what the integration needs from Python, and that is
# not something a reviewer should have to discover from a failed build. So
# the new release's manifest.json requirements are read here, recorded in the
# pin verbatim as `requirements`, and diffed against the ones the previous
# release asked for; every change is reported on stdout as a
# `requirement-change:` line for the workflow to put in the PR body.
#
# Requirements that name a git commit directly (PEP 508 direct references,
# e.g. myq's "myqcloud@git+https://github.com/bvdcode/myqcloud.git@a6dbc72"
# -- myqcloud is not on PyPI at all) are resolved the rest of the way, into
# `gitRequirements`: owner, repo, the full commit, its NAR hash and its date,
# which is everything a fetchFromGitHub needs. Without this a release that
# moves such a commit breaks the workflow until someone hand-writes a PR,
# because the commit would live in the component's .nix file and this script
# only rewrites the pin. See myq/myqcloud.nix, which reads that entry.
#
# Requirements pinned to an exact PyPI version (e.g. myq's "tendcam==1.0.1")
# are resolved too, into `pypiRequirements` (version and sdist hash, which is
# what fetchPypi needs), but only for the packages that already have an entry
# there: whether one is packaged in this repo or comes from nixpkgs is not
# something this script can know, so the pin says. See myq/tendcam.nix. They
# are still reported, since they are new code to review.
#
# A package with an entry that the new release no longer pins exactly is an
# error: the .nix file reading its entry has to change or go, by hand.
#
# Requires curl, jq and nix on PATH.
#
# EXIT CODES
#
#   0  already up to date, nothing written
#   2  pin file was updated
#   1  error
set -uo pipefail

die() {
	echo "update-ha-component: $*" >&2
	exit 1
}

component="${1:-}"
[[ "$component" =~ ^[a-z0-9_]+$ ]] || die "usage: $0 COMPONENT (a directory under hosts/linux/corehub/home-automation)"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pin_file="${repo_root}/hosts/linux/corehub/home-automation/${component}/pin.json"

[ -f "$pin_file" ] || die "$pin_file not found"
repo="$(jq -er .repo "$pin_file")" || die "no repo in $pin_file"
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "unexpected repo in $pin_file: $repo"

auth=()
[ -n "${GH_TOKEN:-}" ] && auth=(-H "Authorization: Bearer ${GH_TOKEN}")
release="$(curl -fsSL "${auth[@]}" "https://api.github.com/repos/${repo}/releases/latest")" ||
	die "could not query the latest release of $repo"

# What the project puts in front of the version in a release tag: "v" unless
# the pin says otherwise (thomluther/ha-anker-solix tags the bare version).
# The same field custom-component.nix reads, so both build the same tag.
tag_prefix="$(jq -r '.tagPrefix // "v"' "$pin_file")"
[[ "$tag_prefix" =~ ^[A-Za-z]*$ ]] || die "unexpected tagPrefix in $pin_file: $tag_prefix"

tag="$(jq -er '.tag_name' <<<"$release")" || die "no tag_name in the release"
version="${tag#"$tag_prefix"}"
# The version is spliced into a tag and a store path, so refuse anything that
# is not a plain dotted version. This also catches a project that changes the
# form of its tags: with the wrong prefix the "v" stays on the version here.
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "unexpected release tag: $tag"

current="$(jq -er .version "$pin_file")" || die "could not read version from $pin_file"

echo "pinned: $current"
echo "latest: $version"

if [ "$current" = "$version" ]; then
	echo "already up to date"
	exit 0
fi

asset="$(jq -r '.asset // empty' "$pin_file")"

if [ -n "$asset" ]; then
	# The asset name is spliced into a URL, so refuse anything that is not a
	# plain file name.
	[[ "$asset" =~ ^[A-Za-z0-9_.-]+$ ]] || die "unexpected asset in $pin_file: $asset"
	jq -e --arg asset "$asset" 'any(.assets[]; .name == $asset)' <<<"$release" >/dev/null ||
		die "release $tag has no asset named $asset"
	# Rebuilt from the prefix and the version rather than taken from the
	# release, so it is the same URL custom-component.nix fetches: a release
	# tagged in another form fails here, before the pin is written.
	url="https://github.com/${repo}/releases/download/${tag_prefix}${version}/${asset}"
	echo "prefetching ${url}..."
	prefetched="$(nix store prefetch-file --unpack --json "$url")" ||
		die "could not prefetch $url"
else
	echo "prefetching github:${repo}/${tag_prefix}${version}..."
	prefetched="$(nix flake prefetch --json "github:${repo}/${tag_prefix}${version}")" ||
		die "could not prefetch tag ${tag_prefix}${version}"
fi

hash="$(jq -er .hash <<<"$prefetched")" || die "no hash in the prefetch result"
store_path="$(jq -er .storePath <<<"$prefetched")" || die "no storePath in the prefetch result"

# The new release's requirements, from the source just fetched. Both shapes
# custom-component.nix builds from: an asset that is the integration
# directory itself (manifest.json at the root), or a tag's source tree, where
# it sits under custom_components/<domain>/. Same two locations the
# manifest-check hook looks in.
manifest="${store_path}/manifest.json"
[ -f "$manifest" ] || manifest="${store_path}/custom_components/${component}/manifest.json"
[ -f "$manifest" ] || die "no manifest.json for $component in $store_path"

requirements="$(jq -c '.requirements // []' "$manifest")" ||
	die "could not read requirements from $manifest"

# Reported below, so a release that changes what Python packages the
# integration needs says so in the bump PR instead of only failing the build.
old_requirements="$(jq -c '.requirements // []' "$pin_file")"

# Resolve the requirements that name a git commit directly. A PEP 508 direct
# reference splits on the first "@" into the package name and the URL, and
# the git URL carries the commit after a final "@".
git_requirements='{}'
while IFS= read -r requirement; do
	[ -n "$requirement" ] || continue

	name="${requirement%%@*}"
	url="${requirement#*@}"
	ref="${url##*@}"
	url="${url%@*}"

	# Only GitHub is resolvable here, since the prefetch is a github: flake
	# ref. Anything else must be dealt with deliberately, not pinned wrong.
	url="${url%.git}"
	[[ "$url" =~ ^git\+https://github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$ ]] ||
		die "cannot resolve the git requirement $requirement (only github.com is supported)"
	req_owner="${BASH_REMATCH[1]}"
	req_repo="${BASH_REMATCH[2]}"
	[[ "$ref" =~ ^[0-9a-f]{7,40}$ ]] || die "unexpected commit in $requirement: $ref"

	# A manifest may abbreviate the commit (myq 0.2.29 did), and both the
	# recorded rev and the version string want the full one, so ask GitHub.
	commit="$(curl -fsSL "${auth[@]}" "https://api.github.com/repos/${req_owner}/${req_repo}/commits/${ref}")" ||
		die "could not query commit $ref of ${req_owner}/${req_repo}"
	rev="$(jq -er '.sha' <<<"$commit")" || die "no sha for commit $ref of ${req_owner}/${req_repo}"
	[[ "$rev" =~ ^[0-9a-f]{40}$ ]] || die "unexpected sha for commit $ref: $rev"
	# The committer date, as nixpkgs' "0-unstable-<date>" versions want it.
	date="$(jq -er '.commit.committer.date | split("T")[0]' <<<"$commit")" ||
		die "no committer date for commit $rev"

	echo "prefetching github:${req_owner}/${req_repo}/${rev} (requirement $name)..."
	req_hash="$(nix flake prefetch --json "github:${req_owner}/${req_repo}/${rev}" | jq -er .hash)" ||
		die "could not prefetch commit $rev of ${req_owner}/${req_repo}"

	git_requirements="$(jq -c \
		--arg name "$name" --arg owner "$req_owner" --arg repo "$req_repo" \
		--arg rev "$rev" --arg hash "$req_hash" --arg date "$date" \
		'. + {($name): {owner: $owner, repo: $repo, rev: $rev, hash: $hash, date: $date}}' \
		<<<"$git_requirements")" || die "could not record the git requirement $name"
done < <(jq -r '.[] | select(contains("@git+"))' <<<"$requirements")

# Resolve the exact PyPI pins of the packages this repo builds itself, which
# are the ones the pin already has an entry for.
pypi_packages="$(jq -ce '.pypiRequirements // {} | if type == "object" then keys_unsorted else error("not an object") end' "$pin_file")" ||
	die "pypiRequirements in $pin_file is not an object"
pypi_requirements='{}'
while IFS= read -r name; do
	[ -n "$name" ] || continue
	# Name and version are spliced into a URL, so refuse anything that is not
	# plain. This also rejects extras and environment markers.
	[[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]] || die "unexpected package in pypiRequirements: $name"
	req_version="$(jq -r --arg prefix "${name}==" \
		'[.[] | select(startswith($prefix)) | ltrimstr($prefix)] | first // empty' <<<"$requirements")" ||
		die "could not look up $name in the requirements"
	[[ "$req_version" =~ ^[0-9][0-9A-Za-z.]*$ ]] ||
		die "$name is in pypiRequirements but $tag does not pin it to an exact version"

	echo "looking up $name $req_version on PyPI..."
	# No GitHub token here: this is not GitHub.
	pypi="$(curl -fsSL "https://pypi.org/pypi/${name}/${req_version}/json")" ||
		die "could not query $name $req_version on PyPI"
	# The file fetchPypi downloads by default.
	sha256="$(jq -er --arg file "${name}-${req_version}.tar.gz" \
		'.urls[] | select(.packagetype == "sdist" and .filename == $file) | .digests.sha256' <<<"$pypi")" ||
		die "$name $req_version has no sdist named ${name}-${req_version}.tar.gz on PyPI"
	[[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || die "unexpected sha256 for $name $req_version: $sha256"
	req_hash="$(nix hash convert --hash-algo sha256 --to sri "$sha256")" ||
		die "could not convert the hash of $name $req_version"

	pypi_requirements="$(jq -c --arg name "$name" --arg version "$req_version" --arg hash "$req_hash" \
		'. + {($name): {version: $version, hash: $hash}}' <<<"$pypi_requirements")" ||
		die "could not record the PyPI requirement $name"
done < <(jq -r '.[]' <<<"$pypi_packages")

# Every requirement whose text changed, so the PR body can carry it. A git
# requirement that only moved commit is resolved above and needs no action,
# so it is left out; anything else is either new code to review or may need
# a package this repo does not have yet. One appearing for the first time IS
# reported even though it resolves, because nothing here packages it yet --
# which is exactly how myq 0.2.28 broke.
while IFS= read -r line; do
	[ -n "$line" ] || continue
	echo "requirement-change: $line"
done < <(jq -rn --argjson old "$old_requirements" --argjson new "$requirements" '
	# The package name, whichever way the requirement pins it.
	def pkg: split("@")[0] | split("==")[0] | split("~=")[0] | split(">=")[0] | split("<")[0];
	def by_pkg: map({key: pkg, value: .}) | from_entries;
	($old | by_pkg) as $o
	| ($new | by_pkg) as $n
	| ($o + $n | keys_unsorted)[]
	| . as $k
	| if $o[$k] == $n[$k] then empty
	  elif $o[$k] == null then "added \($n[$k])"
	  elif $n[$k] == null then "removed \($o[$k])"
	  elif ($n[$k] | contains("@git+")) then empty
	  else "\($o[$k]) -> \($n[$k])"
	  end
')

tmp="$(mktemp)"
# Writes the pin's fields in order, carrying `tagPrefix` and `asset` over when
# they are set and `gitRequirements` / `pypiRequirements` only when there are
# any. tagPrefix is written only when the pin already said it, so the pins that
# use the default "v" do not all gain a field stating it.
jq -n --arg repo "$repo" --arg version "$version" --arg hash "$hash" --arg asset "$asset" \
	--argjson requirements "$requirements" --argjson gitRequirements "$git_requirements" \
	--argjson pypiRequirements "$pypi_requirements" \
	--argjson tagPrefix "$(jq '.tagPrefix // null' "$pin_file")" \
	'{repo: $repo, version: $version}
	 + (if $tagPrefix == null then {} else {tagPrefix: $tagPrefix} end)
	 + (if $asset == "" then {} else {asset: $asset} end)
	 + {hash: $hash, requirements: $requirements}
	 + (if ($gitRequirements | length) == 0 then {} else {gitRequirements: $gitRequirements} end)
	 + (if ($pypiRequirements | length) == 0 then {} else {pypiRequirements: $pypiRequirements} end)' >"$tmp" ||
	die "could not write pin"
mv "$tmp" "$pin_file" || die "could not replace $pin_file"

echo "updated to $version ($hash)"
exit 2
