#!/usr/bin/env bash
#
# trash-prune-test.sh -- hermetic tests for
# features/common/trash/prune-trash.sh, the ExecStart of the daily autotrash
# user service.
#
# The script's whole job is picking the right set of trash directories: the
# home trash plus every $topdir trash directory on a real filesystem, because
# a file deleted on another mount is trashed there and nothing used to empty
# it: on maranello the daily run reported success every morning while items
# in /home/fred/GitHub/.Trash-1000 aged past 10 days untouched. Each case
# therefore runs the real script against a fake mount table and the real
# autotrash, and checks both what was purged and what was left alone --
# including that no trash directory is ever created on another filesystem.
#
# No network, no root, no Nix daemon: runs as a flake check
# (`.#checks.<system>.trash-prune`) and as a pre-commit hook.
#
# Usage: bash scripts/tests/trash-prune-test.sh   (from the repo root)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PRUNE="$ROOT/features/common/trash/prune-trash.sh"
REPAIR="$ROOT/features/common/trash/repair-trashinfo.py"
export PYTHONDONTWRITEBYTECODE=1

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

UID_NOW="$(id -u)"

PASS=0
FAIL=0

ok() { PASS=$((PASS + 1)); }
bad() {
    FAIL=$((FAIL + 1))
    printf 'FAIL: %s\n' "$1" >&2
    [[ $# -lt 2 ]] || printf '      %s\n' "${@:2}" >&2
}
eq() { # name expected actual
    if [[ "$2" == "$3" ]]; then ok; else bad "$1" "expected: $2" "actual:   $3"; fi
}
yes_() { # name cmd...
    local name="$1"
    shift
    if "$@" >/dev/null 2>&1; then ok; else bad "$name" "expected success: $*"; fi
}
no_() { # name cmd...
    local name="$1"
    shift
    if "$@" >/dev/null 2>&1; then bad "$name" "expected failure: $*"; else ok; fi
}

# autotrash-repair is a separate derivation in the real service; stand it up
# from the same source the module reads.
#
# The shebang resolves the interpreters in use rather than going through
# /usr/bin/env, which does not exist inside the Nix build sandbox this runs in
# as a flake check.
mkdir -p "$WORK/bin"
printf '#!%s\nexec %s "%s" "$@"\n' \
    "$(command -v bash)" "$(command -v python3)" "$REPAIR" \
    >"$WORK/bin/autotrash-repair"
chmod +x "$WORK/bin/autotrash-repair"
export PATH="$WORK/bin:$PATH"

# pkgs.writeShellApplication runs the script with these on, so the tests have
# to as well: an unguarded failure must show up here, not only in production.
run_prune() { # MOUNTS_FILE XDG_DATA_HOME
    TRASH_PRUNE_MOUNTS="$1" XDG_DATA_HOME="$2" HOME="$2" \
        bash -o errexit -o nounset -o pipefail "$PRUNE"
}

# new_trash PATH -> a valid, empty trash directory at PATH
new_trash() {
    mkdir -p "$1/info" "$1/files"
    printf '%s\n' "$1"
}

# add_item TRASH NAME AGE_DATE [TRASHINFO_CONTENT]
# Default content is a valid entry deleted at AGE_DATE.
add_item() {
    local trash="$1" name="$2" date="$3" body="${4-}"
    printf 'x\n' >"$trash/files/$name"
    if [[ -z $body ]]; then
        body=$'[Trash Info]\nPath=/tmp/'"$name"$'\nDeletionDate='"$date"
    fi
    printf '%s\n' "$body" >"$trash/info/$name.trashinfo"
    touch -d "$date" "$trash/info/$name.trashinfo"
}

items() { # TRASH -> sorted names still in files/
    find "$1/files" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | sort | tr '\n' ' '
}

OLD="$(date -d '30 days ago' +%Y-%m-%dT%H:%M:%S)"
NEW="$(date -d '1 day ago' +%Y-%m-%dT%H:%M:%S)"

# ---------------------------------------------------------------------------
# The home trash and every $topdir trash directory are purged together
# ---------------------------------------------------------------------------

XDG="$WORK/xdg"
HOME_TRASH="$(new_trash "$XDG/Trash")"
add_item "$HOME_TRASH" home-old "$OLD"
add_item "$HOME_TRASH" home-new "$NEW"

# A second filesystem, trashed to in the $topdir/.Trash-$uid form.
DISK="$WORK/disk"
DISK_TRASH="$(new_trash "$DISK/.Trash-$UID_NOW")"
add_item "$DISK_TRASH" disk-old "$OLD"
add_item "$DISK_TRASH" disk-new "$NEW"

# A third, using the sysadmin-created sticky $topdir/.Trash/$uid form.
SHARED="$WORK/shared"
SHARED_TRASH="$(new_trash "$SHARED/.Trash/$UID_NOW")"
chmod +t "$SHARED/.Trash"
add_item "$SHARED_TRASH" shared-old "$OLD"
add_item "$SHARED_TRASH" shared-new "$NEW"

# A filesystem nothing was ever trashed on.
EMPTY="$WORK/empty"
mkdir -p "$EMPTY"

# Not a block device: a pseudo filesystem has no files of its own to trash,
# and a network mount must not be stat-ed at all (a dead server would hang
# the purge of every real filesystem behind it).
PSEUDO="$WORK/pseudo"
PSEUDO_TRASH="$(new_trash "$PSEUDO/.Trash-$UID_NOW")"
add_item "$PSEUDO_TRASH" pseudo-old "$OLD"

NET="$WORK/net"
NET_TRASH="$(new_trash "$NET/.Trash-$UID_NOW")"
add_item "$NET_TRASH" net-old "$OLD"

MOUNTS="$WORK/mounts"
cat >"$MOUNTS" <<EOF
/dev/fake1 $DISK ext4 rw,relatime 0 0
/dev/fake2 $SHARED ext4 rw,relatime 0 0
/dev/fake3 $EMPTY ext4 rw,relatime 0 0
tmpfs $PSEUDO tmpfs rw,nosuid 0 0
nas:/export $NET nfs4 rw 0 0
proc /proc proc rw 0 0
EOF

out="$(run_prune "$MOUNTS" "$XDG")" && rc=0 || rc=$?
eq "happy path: exit status" 0 "$rc"
eq "home trash: old item purged, fresh kept" "home-new " "$(items "$HOME_TRASH")"
eq "mount trash: old item purged, fresh kept" "disk-new " "$(items "$DISK_TRASH")"
eq "sticky .Trash/\$uid: old item purged, fresh kept" "shared-new " "$(items "$SHARED_TRASH")"
no_ "no trash directory is created on another filesystem" test -e "$EMPTY/.Trash-$UID_NOW"
eq "pseudo filesystem skipped" "pseudo-old " "$(items "$PSEUDO_TRASH")"
eq "network filesystem skipped" "net-old " "$(items "$NET_TRASH")"
case "$out" in
*"processed 3 trash directories"*) ok ;;
*) bad "processed count reported" "output: $out" ;;
esac

# ---------------------------------------------------------------------------
# A broken entry on one filesystem does not stop the others
#
# This is why each directory is repaired and purged on its own (-T) instead of
# using autotrash --trash-mounts: one .trashinfo autotrash cannot parse aborts
# its whole run, which with --trash-mounts would be every filesystem's purge.
# ---------------------------------------------------------------------------

XDG="$WORK/xdg2"
HOME_TRASH="$(new_trash "$XDG/Trash")"
add_item "$HOME_TRASH" home-old "$OLD"

DISK="$WORK/disk2"
DISK_TRASH="$(new_trash "$DISK/.Trash-$UID_NOW")"
add_item "$DISK_TRASH" broken "$OLD" $'[Trash Info]\nPath=/tmp/broken'

MOUNTS="$WORK/mounts2"
printf '/dev/fake1 %s ext4 rw 0 0\n' "$DISK" >"$MOUNTS"

run_prune "$MOUNTS" "$XDG" >/dev/null && rc=0 || rc=$?
eq "broken entry: exit status still 0" 0 "$rc"
eq "broken entry: repaired and purged" "" "$(items "$DISK_TRASH")"
eq "broken entry: home trash still purged" "" "$(items "$HOME_TRASH")"

# ---------------------------------------------------------------------------
# Shapes that must be refused or ignored
# ---------------------------------------------------------------------------

XDG="$WORK/xdg3"
new_trash "$XDG/Trash" >/dev/null

# A symlinked trash directory is refused: following it would purge files
# outside the filesystem they were trashed on.
LINKED="$WORK/linked"
mkdir -p "$LINKED"
TARGET="$(new_trash "$WORK/link-target")"
add_item "$TARGET" linked-old "$OLD"
ln -s "$TARGET" "$LINKED/.Trash-$UID_NOW"

# So is a trash directory whose files/ or info/ is a symlink. autotrash joins
# "files" with each item's name, so a files -> elsewhere symlink makes an old
# .trashinfo entry delete a file that was never trashed at all (autotrash 0.4.7
# deletes the sentinel below if this guard is removed).
PLANTED="$WORK/planted"
mkdir -p "$PLANTED/.Trash-$UID_NOW/info" "$WORK/outside"
printf 'precious\n' >"$WORK/outside/sentinel"
ln -s "$WORK/outside" "$PLANTED/.Trash-$UID_NOW/files"
printf '[Trash Info]\nPath=/tmp/sentinel\nDeletionDate=%s\n' "$OLD" \
    >"$PLANTED/.Trash-$UID_NOW/info/sentinel.trashinfo"

PLANTED_INFO="$WORK/planted-info"
mkdir -p "$PLANTED_INFO/.Trash-$UID_NOW/files" "$WORK/outside-info"
printf '[Trash Info]\nPath=/tmp/x\n' >"$WORK/outside-info/x.trashinfo"
ln -s "$WORK/outside-info" "$PLANTED_INFO/.Trash-$UID_NOW/info"

# An unwritable trash directory cannot be purged, and is not an error.
LOCKED="$WORK/locked"
LOCKED_TRASH="$(new_trash "$LOCKED/.Trash-$UID_NOW")"
add_item "$LOCKED_TRASH" locked-old "$OLD"
chmod a-w "$LOCKED_TRASH"

# $topdir/.Trash without the sticky bit is not trusted by the spec.
LOOSE="$WORK/loose"
LOOSE_TRASH="$(new_trash "$LOOSE/.Trash/$UID_NOW")"
add_item "$LOOSE_TRASH" loose-old "$OLD"

# The same filesystem reachable at two mount points is one trash directory,
# not two, which is why identity is the device and inode rather than the path.
# A real bind mount cannot be made in a hermetic, rootless check, so this
# covers the two shapes that can: a repeated mount point, and a second mount
# point that is a symlink to the first.
BOUND="$WORK/bound"
BOUND_TRASH="$(new_trash "$BOUND/.Trash-$UID_NOW")"
add_item "$BOUND_TRASH" bound-old "$OLD"
ln -s "$BOUND" "$WORK/bound-alias"

MOUNTS="$WORK/mounts3"
cat >"$MOUNTS" <<EOF
/dev/fake1 $LINKED ext4 rw 0 0
/dev/fake2 $LOCKED ext4 rw 0 0
/dev/fake3 $LOOSE ext4 rw 0 0
/dev/fake4 $PLANTED ext4 rw 0 0
/dev/fake5 $PLANTED_INFO ext4 rw 0 0
/dev/fake6 $BOUND ext4 rw 0 0
/dev/fake6 $BOUND ext4 rw 0 0
/dev/fake6 $WORK/bound-alias ext4 rw 0 0
EOF

out="$(run_prune "$MOUNTS" "$XDG")" && rc=0 || rc=$?
eq "refused shapes: exit status" 0 "$rc"
eq "symlinked trash directory ignored" "linked-old " "$(items "$TARGET")"
eq "unwritable trash directory skipped" "locked-old " "$(items "$LOCKED_TRASH")"
eq "non-sticky .Trash ignored" "loose-old " "$(items "$LOOSE_TRASH")"
eq "symlinked files/: the outside file survives" "sentinel" "$(ls -A "$WORK/outside")"
eq "symlinked info/: the outside entry survives" "x.trashinfo" "$(ls -A "$WORK/outside-info")"
eq "one filesystem at two mount points purged once" "" "$(items "$BOUND_TRASH")"
case "$out" in
# The home trash and the bound one, counted once.
*"processed 2 trash directories"*) ok ;;
*) bad "refused shapes: processed count" "output: $out" ;;
esac
chmod u+w "$LOCKED_TRASH"

# ---------------------------------------------------------------------------
# A filesystem that genuinely fails is reported, and does not stop the rest
#
# Unlike the repairable entry above, these two cannot be fixed: the run must
# come back non-zero (so the unit fails and the node_exporter user-unit metric
# sees it) while every other filesystem is still purged.
# ---------------------------------------------------------------------------

XDG="$WORK/xdg6"
new_trash "$XDG/Trash" >/dev/null

# Repair itself fails: info/ cannot be listed.
UNREADABLE="$WORK/unreadable"
UNREADABLE_TRASH="$(new_trash "$UNREADABLE/.Trash-$UID_NOW")"
add_item "$UNREADABLE_TRASH" unreadable-old "$OLD"
chmod 000 "$UNREADABLE_TRASH/info"

# Repair succeeds, autotrash fails: the item cannot be unlinked.
UNPURGEABLE="$WORK/unpurgeable"
UNPURGEABLE_TRASH="$(new_trash "$UNPURGEABLE/.Trash-$UID_NOW")"
add_item "$UNPURGEABLE_TRASH" unpurgeable-old "$OLD"
chmod a-w "$UNPURGEABLE_TRASH/files"

# Listed last: it must still be purged after both failures.
LATER="$WORK/later"
LATER_TRASH="$(new_trash "$LATER/.Trash-$UID_NOW")"
add_item "$LATER_TRASH" later-old "$OLD"

MOUNTS="$WORK/mounts6"
cat >"$MOUNTS" <<EOF
/dev/fake1 $UNREADABLE ext4 rw 0 0
/dev/fake2 $UNPURGEABLE ext4 rw 0 0
/dev/fake3 $LATER ext4 rw 0 0
EOF

out="$(run_prune "$MOUNTS" "$XDG" 2>&1)" && rc=0 || rc=$?
eq "failing filesystem: exit status is non-zero" 1 "$rc"
eq "failed repair: nothing deleted" "unreadable-old " "$(items "$UNREADABLE_TRASH")"
eq "failed purge: the item is kept" "unpurgeable-old " "$(items "$UNPURGEABLE_TRASH")"
eq "a later filesystem is still purged" "" "$(items "$LATER_TRASH")"
case "$out" in
*"could not repair $UNREADABLE_TRASH"*) ok ;;
*) bad "failed repair is named in the output" "output: $out" ;;
esac
case "$out" in
*"autotrash failed on $UNPURGEABLE_TRASH"*) ok ;;
*) bad "failed purge is named in the output" "output: $out" ;;
esac
chmod 700 "$UNREADABLE_TRASH/info"
chmod u+w "$UNPURGEABLE_TRASH/files"

# ---------------------------------------------------------------------------
# Mount paths are octal-unescaped, as the kernel writes them
# ---------------------------------------------------------------------------

XDG="$WORK/xdg4"
new_trash "$XDG/Trash" >/dev/null

SPACED="$WORK/with space"
SPACED_TRASH="$(new_trash "$SPACED/.Trash-$UID_NOW")"
add_item "$SPACED_TRASH" spaced-old "$OLD"

MOUNTS="$WORK/mounts4"
printf '/dev/fake1 %s ext4 rw 0 0\n' "${SPACED// /\\040}" >"$MOUNTS"

run_prune "$MOUNTS" "$XDG" >/dev/null
eq "mount path with a space is purged" "" "$(items "$SPACED_TRASH")"

# ---------------------------------------------------------------------------
# A home trash that has never been used is created, not an error
# ---------------------------------------------------------------------------

XDG="$WORK/xdg5"
mkdir -p "$XDG"
MOUNTS="$WORK/mounts5"
: >"$MOUNTS"

yes_ "unused home trash: succeeds" run_prune "$MOUNTS" "$XDG"
yes_ "unused home trash: created" test -d "$XDG/Trash/info"

# ---------------------------------------------------------------------------

printf 'trash-prune: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
