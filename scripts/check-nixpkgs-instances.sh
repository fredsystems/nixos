#!/usr/bin/env bash
#
# check-nixpkgs-instances.sh -- verify that every hand-rolled nixpkgs
# package-set instance in the module tree inherits the host's own overlays
# and nixpkgs config instead of starting from nothing.
#
# WHY THIS EXISTS
#
# hosts/linux/fredhub/configuration.nix and
# hosts/linux/corehub/home-automation/unstable.nix each build their own
# `import inputs.nixpkgs { }` to take a handful of packages from the
# unstable channel on a stable-channel host. Such an instance is NOT the
# one flake/lib/mk-system.nix configures: it starts with no overlays and
# no nixpkgs config at all. Both did exactly that for months, so every
# package fix this repo carries in overlays/default.nix silently skipped
# the unstable packages those two hosts use -- which is how open-webui
# broke on the otel-contrib-5118-sqlalchemy-2-1 fix and zwave-js-server
# on nixpkgs-nodejs-26-zwave-js-server: the fix was present for `pkgs`
# and absent for the package actually being built.
#
# Listing the overlays again in the instance is not enough either: it
# then drifts from mk-system.nix's list the moment an entry is added
# there. The instance has to take the host's own `nixpkgs.*`, so that it
# differs from `pkgs` in the TREE it comes from and in nothing else.
#
# WHAT THIS CHECKS
#
# Every `.nix` file under the module tree (hosts/, modules/, features/,
# profiles/, home-profiles/, dotfiles/) is scanned for a package-set
# instantiation: `import inputs.nixpkgs { ... }`, `import nixpkgs-kernel
# { ... }`, and so on. Text inside double quotes is ignored, so an
# `lib.literalExpression "import inputs.nixpkgs { }"` used as a
# `defaultText` is not a subject.
#
# For each one, the attribute set it opens must take BOTH `overlays` and
# `config` from `pkgs`, as one `inherit` or as several:
#
#     inherit (pkgs) overlays config;
#     inherit (pkgs) overlays;
#     inherit (pkgs) config;
#
# `overlays = pkgs.overlays;` is deliberately NOT accepted: statix's
# manual_inherit_from rejects that spelling everywhere in this repo
# anyway, so accepting it here would describe code that cannot be
# committed.
#
# From `pkgs`, NOT from `config.nixpkgs.*`. The option records what the
# module system was ASKED to build; `pkgs.overlays` / `pkgs.config` are
# the package set's own record of how it WAS built. The two diverge when
# a package set is handed in from outside the module system (`nixpkgs.pkgs
# = <some other instance>`, which test harnesses and nested evaluations
# do), and there the option can sit at its empty default while the set in
# use carries a full overlay list -- so copying the option would quietly
# build the unfixed package this check exists to prevent. The `pkgs`
# spelling is correct in both cases, so it is the one required here.
#
# flake/ is deliberately NOT scanned: the dev shell, the flake checks and
# flake/exports.nix instantiate nixpkgs as the flake's own plumbing,
# where there is no host `config` to inherit from, and
# flake/lib/mk-system.nix is where the canonical overlay list lives.
#
# ESCAPE HATCH
#
# A comment line containing `nixpkgs-instance-exempt:` followed by a
# reason, in the contiguous comment block directly above the instance,
# exempts it -- for the case where a deliberately pristine package set is
# the point. The reason is required; the marker alone does not count.
#
# Usage: bash scripts/check-nixpkgs-instances.sh [ROOT]
#   ROOT  repository root to scan (default: .)
set -euo pipefail

ROOT="${1:-.}"

if [[ ! -d "$ROOT" ]]; then
  echo "error: $ROOT is not a directory" >&2
  exit 1
fi

SCAN_DIRS=(
  hosts
  modules
  features
  profiles
  home-profiles
  dotfiles
)

errors=()
instances=0
exempt=0

# Files to scan: every .nix under the module tree. A missing directory is
# not an error (the fixtures only carry the directories they need).
mapfile -t files < <(
  for dir in "${SCAN_DIRS[@]}"; do
    [[ -d "$ROOT/$dir" ]] || continue
    find "$ROOT/$dir" -type f -name '*.nix'
  done | sort
)

for file in "${files[@]}"; do
  # Line numbers of every package-set instantiation in this file, with
  # double-quoted spans blanked first so a Nix expression quoted inside a
  # string (`defaultText`, an example, a description) is not a subject.
  mapfile -t starts < <(
    sed 's/"[^"]*"/""/g' "$file" |
      grep -nE 'import[[:space:]]+(inputs\.)?nixpkgs[A-Za-z0-9_-]*[[:space:]]*\{' |
      cut -d: -f1
  )

  for start in "${starts[@]}"; do
    [[ -z "$start" ]] && continue
    instances=$((instances + 1))

    # The attribute set this instance opens: from the match down to the
    # first line that is just a closing brace, which nixfmt guarantees for
    # a multi-line set. A single-line instance closes on its own line, and
    # the window is then that one line.
    body="$(
      awk -v start="$start" '
        NR < start { next }
        { print }
        NR == start && /\}/ { exit }
        NR > start && /^[[:space:]]*\};?[[:space:]]*$/ { exit }
      ' "$file"
    )"

    # The contiguous comment block directly above the instance (no blank
    # line in between), walked upward, for the exemption marker.
    marker=""
    line=$((start - 1))
    while ((line >= 1)); do
      text="$(sed -n "${line}p" "$file")"
      trimmed="${text#"${text%%[![:space:]]*}"}"
      [[ "$trimmed" == \#* ]] || break
      if [[ "$trimmed" == *"nixpkgs-instance-exempt:"* ]]; then
        reason="${trimmed#*nixpkgs-instance-exempt:}"
        reason="${reason//[[:space:]]/}"
        [[ -n "$reason" ]] && marker="$trimmed"
      fi
      line=$((line - 1))
    done

    if [[ -n "$marker" ]]; then
      exempt=$((exempt + 1))
      continue
    fi

    has_overlays=0
    has_config=0

    # Every `inherit (pkgs) ... ;` in the set, since one statement may
    # list both names or each may have its own.
    while IFS= read -r statement; do
      [[ -z "$statement" ]] && continue
      [[ "$statement" == *overlays* ]] && has_overlays=1
      [[ "$statement" == *config* ]] && has_config=1
    done < <(grep -o 'inherit (pkgs)[^;]*;' <<<"$body" || true)

    missing=()
    ((has_overlays == 1)) || missing+=("overlays")
    ((has_config == 1)) || missing+=("config")

    if [[ ${#missing[@]} -gt 0 ]]; then
      note=""
      # The near-miss: taking them from the module system's own option
      # rather than from the package set actually in use.
      if [[ "$body" == *"config.nixpkgs.overlays"* || "$body" == *"inherit (config.nixpkgs)"* ]]; then
        note=" (takes them from config.nixpkgs, which records what the module system was asked to build rather than what pkgs was built with -- use pkgs)"
      fi
      errors+=("  ${file#"$ROOT"/}:${start}: package-set instance does not take pkgs' ${missing[*]}${note}")
    fi
  done
done

if [[ ${#errors[@]} -gt 0 ]]; then
  echo 'nixpkgs-instances: a hand-rolled package set must differ from pkgs in its TREE and nothing else:' >&2
  for e in "${errors[@]}"; do
    echo "$e" >&2
  done
  cat >&2 <<'HINT'
Add, inside the instance's attribute set:

    inherit (pkgs) overlays config;

Starting from nothing drops every fix in overlays/default.nix, so a
package this repo has already unbroken for `pkgs` is built unfixed here.
Restating mk-system.nix's overlay list instead would drift from it, and
taking it from `config.nixpkgs` reads the module system's option, which
records what it was asked to build rather than what `pkgs` was built
with -- the two diverge when a package set is handed in from outside it.

If a pristine package set really is the point, put a comment line reading
"# nixpkgs-instance-exempt: <reason>" directly above the instance.
HINT
  exit 1
fi

echo "nixpkgs-instances: all ${instances} package-set instances in the module tree take pkgs' overlays and config (${exempt} exempt)"
