#!/usr/bin/env bash
#
# update-daloradius.sh -- re-pin hosts/linux/fredvps/daloradius/source.json to
# the latest daloRADIUS release, and describe what the upgrade will do to the
# database.
#
# The release tag is the source of truth for the version: upstream's own
# version.php is not reliably bumped (the 2.4 tag reports "2.3"). Releases
# only, never master, which carries migrations no release has shipped.
#
# A release can ship SQL migrations. fredvps's daloradius-migrate service
# (hosts/linux/fredvps/daloradius/default.nix) applies new ones on deploy,
# once each and keyed by file name, after dumping the database. So this
# reports, for the PR description:
#
#   - migrations added since the pinned commit (they will run on deploy);
#   - new or edited migrations that are not SQL, which nothing applies: the
#     package build fails until they are reviewed
#     (hosts/linux/fredvps/daloradius/package.nix);
#   - migrations upstream edited after shipping, and changes to the index
#     script (neither re-runs, since the name is already recorded);
#   - whether the release notes mention security fixes.
#
# Requires curl, jq and nix on PATH. GH_TOKEN, if set, is used for the GitHub
# API. The PR description is written to $DALORADIUS_NOTES (default:
# daloradius-update-notes.md in the current directory).
#
# EXIT CODES
#
#   0  already up to date, nothing written
#   2  source.json was updated, notes written
#   1  error

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pin_file="${repo_root}/hosts/linux/fredvps/daloradius/source.json"
notes="${DALORADIUS_NOTES:-daloradius-update-notes.md}"
repo="lirantal/daloradius"
api="https://api.github.com/repos/${repo}"

die() {
	echo "update-daloradius: $*" >&2
	exit 1
}

gh_api() {
	local auth=()
	[ -n "${GH_TOKEN:-}" ] && auth=(-H "Authorization: Bearer ${GH_TOKEN}")
	curl -fsSL "${auth[@]}" -H "Accept: application/vnd.github+json" "${api}$1"
}

# A path's contents at a ref, or nothing if it does not exist there (releases
# before 2.3 have no migrations at all). Any other failure is an error.
gh_contents() {
	local auth=() body status
	[ -n "${GH_TOKEN:-}" ] && auth=(-H "Authorization: Bearer ${GH_TOKEN}")
	body="$(mktemp)"
	status="$(curl -sSL -o "$body" -w '%{http_code}' "${auth[@]}" \
		-H "Accept: application/vnd.github+json" "${api}/contents/$1?ref=$2")" || {
		rm -f "$body"
		return 1
	}
	case "$status" in
	200) cat "$body" ;;
	404) ;;
	*)
		echo "GitHub API returned $status for $1 at $2" >&2
		rm -f "$body"
		return 1
		;;
	esac
	rm -f "$body"
}

# name<TAB>blob sha for every file directly in contrib/db/migrations at a ref,
# bar its README.
migrations_at() {
	local listing
	listing="$(gh_contents contrib/db/migrations "$1")" || return 1
	[ -n "$listing" ] || return 0
	jq -er '.[] | select(.type == "file" and .name != "README.md") | "\(.name)\t\(.sha)"' <<<"$listing" |
		LC_ALL=C sort
}

index_sha_at() {
	local file
	file="$(gh_contents contrib/db/update-performance-indexes.sql "$1")" || return 1
	[ -n "$file" ] || return 0
	jq -er .sha <<<"$file"
}

[ -f "$pin_file" ] || die "$pin_file not found"

release="$(gh_api /releases/latest)" || die "could not query the latest release"
tag="$(jq -er .tag_name <<<"$release")" || die "no tag_name in the release"
release_url="$(jq -er .html_url <<<"$release")" || die "no html_url in the release"

current_version="$(jq -er .version "$pin_file")" || die "could not read version from $pin_file"
current_rev="$(jq -er .rev "$pin_file")" || die "could not read rev from $pin_file"

echo "pinned: $current_version ($current_rev)"
echo "latest: $tag"

if [ "$current_version" = "$tag" ]; then
	echo "already up to date"
	exit 0
fi

# Peels an annotated tag to its commit.
rev="$(gh_api "/commits/${tag}" | jq -er .sha)" || die "could not resolve $tag to a commit"
[[ $rev =~ ^[0-9a-f]{40}$ ]] || die "unexpected commit id: $rev"

echo "fetching hash for $repo at $rev..."
hash="$(nix flake prefetch --json "github:${repo}/${rev}" | jq -er .hash)" ||
	die "could not prefetch github:${repo}/${rev}"

old_files="$(migrations_at "$current_rev")" || die "could not list migrations at $current_rev"
new_files="$(migrations_at "$rev")" || die "could not list migrations at $rev"
only_sql() { awk -F'\t' '$1 ~ /\.sql$/'; }
old_migrations="$(only_sql <<<"$old_files")"
new_migrations="$(only_sql <<<"$new_files")"
# Whole lines, so an edit counts as well as an addition.
unhandled="$(LC_ALL=C comm -13 <(echo "$old_files") <(echo "$new_files") | awk -F'\t' '$1 != "" && $1 !~ /\.sql$/ { print $1 }')"

# join needs its input in its own collation; migrations_at sorts in C.
added="$(LC_ALL=C join -t $'\t' -v 2 <(cut -f1 <<<"$old_migrations") <(cut -f1 <<<"$new_migrations") || true)"
edited="$(LC_ALL=C join -t $'\t' <(echo "$old_migrations") <(echo "$new_migrations") | awk -F'\t' '$2 != $3 { print $1 }')"

old_index="$(index_sha_at "$current_rev")" || die "could not read the index script at $current_rev"
new_index="$(index_sha_at "$rev")" || die "could not read the index script at $rev"
index_note=""
# Absent before means it is new, and runs on deploy like a migration.
if [ -n "$old_index" ] && [ "$old_index" != "$new_index" ]; then
	index_note="update-performance-indexes.sql changed. It is recorded as applied by name, so the new version will NOT run on deploy; apply it by hand (it is idempotent)."
fi

security=""
if jq -er '.body // ""' <<<"$release" | grep -qiE 'security|CVE-[0-9]|injection|XSS|bypass|vulnerab'; then
	security="The release notes mention security fixes."
fi

tmp="$(mktemp)"
jq -n --arg version "$tag" --arg rev "$rev" --arg hash "$hash" \
	'{version: $version, rev: $rev, hash: $hash}' >"$tmp" || die "could not write pin"
mv "$tmp" "$pin_file" || die "could not replace $pin_file"

{
	echo "Automated bump of daloRADIUS from ${current_version} to [${tag}](${release_url})."
	echo
	[ -n "$security" ] && printf '**%s**\n\n' "$security"
	if [ -n "$added" ]; then
		echo "### Migrations that will run on deploy"
		echo
		echo "\`daloradius-migrate\` dumps the database to /var/lib/daloradius/backups first, then applies, in order:"
		echo
		while IFS= read -r m; do echo "- \`contrib/db/migrations/${m}\`"; done <<<"$added"
		echo
	else
		echo "No new migrations."
		echo
	fi
	if [ -n "$unhandled" ]; then
		echo "### Unreviewed migrations: this PR will not build"
		echo
		echo "\`daloradius-migrate\` only runs \`*.sql\`, so nothing would apply these. Read each one, port what it does, then add it to \`reviewedMigrations\` in \`hosts/linux/fredvps/daloradius/package.nix\` on this branch:"
		echo
		while IFS= read -r m; do echo "- \`contrib/db/migrations/${m}\`"; done <<<"$unhandled"
		echo
	fi
	if [ -n "$edited" ] || [ -n "$index_note" ]; then
		echo "### Needs a look"
		echo
		while IFS= read -r m; do
			[ -n "$m" ] && echo "- \`${m}\` was edited upstream after shipping. It is recorded as applied, so the edit will NOT run."
		done <<<"$edited"
		[ -n "$index_note" ] && echo "- ${index_note}"
		echo
	fi
	echo "The fredvps-radius VM test (lint.yaml) runs this release's migrations against the pre-upgrade schema."
	echo
	echo "Opened automatically by \`.github/workflows/update-daloradius.yaml\`."
} >"$notes" || die "could not write $notes"

echo "updated to $tag ($rev, $hash)"
exit 2
