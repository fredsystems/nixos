#!/usr/bin/env bash
#
# prune-trash.sh -- the ExecStart of the daily autotrash user service.
#
# autotrash empties the HOME trash only ($XDG_DATA_HOME/Trash). A file
# deleted anywhere else cannot be moved across a mount boundary, so the XDG
# trash spec puts it in a trash directory at the top of the filesystem it is
# already on -- $topdir/.Trash-$uid, or $uid inside a sysadmin-created sticky
# $topdir/.Trash -- and nothing ever emptied those. On maranello ~/GitHub is
# its own mount, so most of what gets trashed on that desktop landed in
# /home/fred/GitHub/.Trash-1000 and stayed there for good.
#
# autotrash has -t/--trash-mounts for exactly this, but it is the wrong
# shape: one .trashinfo it cannot parse aborts the entire run, so a single
# broken entry on one filesystem would stop the home trash from being emptied
# too. Each trash directory is therefore repaired and purged on its own (-T),
# and a failure on one is reported without skipping the rest.
#
# Trash directories on other filesystems are only ever emptied here, never
# created: an existing $topdir trash directory is the only evidence that
# anything was ever trashed on that filesystem.
#
# TRASH_PRUNE_MOUNTS overrides the mount table for tests.

set -uo pipefail
export LC_ALL=C

# Matches the --days value this service has always used.
DAYS=10
MOUNTS="${TRASH_PRUNE_MOUNTS:-/proc/self/mounts}"
HOME_TRASH="${XDG_DATA_HOME:-$HOME/.local/share}/Trash"

uid="$(id -u)"
status=0
processed=0
declare -A seen=()

# usable TRASH_DIR -- a trash directory of OURS that autotrash can work on.
#
# Ownership is checked, not just writability: the $uid in the name is a claim,
# not proof. On a filesystem another user can write to (a shared disk, a stick
# formatted elsewhere) they can pre-create .Trash-$uid, and we would then purge
# whatever it contains. Neither the directory nor its info/ and files/ may be a
# symlink, for the same reason: autotrash joins "files" with each item's name,
# so a files -> elsewhere symlink turns an old .trashinfo entry into the
# deletion of a file outside the trash entirely (confirmed against autotrash
# 0.4.7, which loses an outside sentinel that way).
#
# Private permissions are deliberately NOT required. The trash directory this
# was written for is 0755 (gtrash created it), and a FAT stick mounted
# umask=000 presents every directory as 0777, so demanding 0700 would skip
# exactly the filesystems this exists to purge.
usable() {
    [[ -d $1 && ! -L $1 && -O $1 && -w $1 ]] || return 1
    [[ ! -L $1/info && ! -L $1/files ]]
}

# prune TRASH_DIR -- repair it, then delete items older than $DAYS days.
prune() {
    local dir="$1" key
    # Identity is the directory's device and inode, not its path: two mount
    # points of one filesystem reach the same trash directory by two paths, and
    # realpath cannot collapse those (it resolves symlinks, not mounts). The
    # path is the fallback for a home trash the repair step has yet to create.
    key="$(stat -c '%d:%i' -- "$dir" 2>/dev/null || realpath -m -- "$dir")"
    if [[ -n ${seen["$key"]:-} ]]; then
        return 0
    fi
    seen["$key"]=1
    processed=$((processed + 1))

    if ! autotrash-repair "$dir"; then
        printf 'prune-trash: could not repair %s\n' "$dir" >&2
        status=1
        return 0
    fi

    if ! autotrash -q -d "$DAYS" -T "$dir"; then
        printf 'prune-trash: autotrash failed on %s\n' "$dir" >&2
        status=1
    fi
}

# The home trash is autotrash's own default. It is pruned unconditionally:
# the repair step creates an empty one where nothing has ever been trashed,
# which is what every server looks like.
prune "$HOME_TRASH"

# Every other filesystem keeps its trash at the top of its mount. Only mounts
# backed by a block device are considered: a pseudo filesystem has no files of
# its own to trash, and stat-ing a network mount here could hang the purge of
# every real filesystem behind a dead server.
while read -r device target _; do
    [[ $device == /dev/* ]] || continue

    # The mount table octal-escapes the bytes that would otherwise break its
    # own format; \040 (space) is the one that turns up in practice. Turning
    # each backslash into \0 makes those exactly printf's octal escapes.
    target="$(printf '%b' "${target//\\/\\0}")"

    # The sysadmin-created form counts only when it is a sticky, non-symlink
    # directory, as the spec requires.
    shared="$target/.Trash"
    if [[ -d $shared && ! -L $shared && -k $shared ]] && usable "$shared/$uid"; then
        prune "$shared/$uid"
    fi

    if usable "$target/.Trash-$uid"; then
        prune "$target/.Trash-$uid"
    fi
done <"$MOUNTS"

if [[ $processed -eq 1 ]]; then
    printf 'prune-trash: processed 1 trash directory\n'
else
    printf 'prune-trash: processed %d trash directories\n' "$processed"
fi

exit "$status"
