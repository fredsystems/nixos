#!/usr/bin/env bash
#
# check-nixpkgs-instances-test.sh -- hermetic tests for
# scripts/check-nixpkgs-instances.sh, the check that a hand-rolled nixpkgs
# package set in the module tree takes the host's own overlays and nixpkgs
# config rather than starting from nothing.
#
# Each fixture under scripts/tests/fixtures/nixpkgs-instances/<case>/ is a
# miniature module tree exercising one case. The script under test is run
# for real against each one, exactly as it is run against the repo root.
#
# Also runs the script against the real tree, so an instance added without
# the inherits fails here rather than only in CI.
#
# No network, no root, no Nix daemon: runs as a flake check
# (`.#checks.<system>.nixpkgs-instances`) and as a pre-commit hook.
#
# Usage: bash scripts/tests/check-nixpkgs-instances-test.sh  (from the repo root)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/check-nixpkgs-instances.sh"
FIXTURES="$ROOT/scripts/tests/fixtures/nixpkgs-instances"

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
has() { # name needle haystack
  if [[ "$3" == *"$2"* ]]; then ok; else bad "$1" "missing: $2" "in:      ${3//$'\n'/ | }"; fi
}
lacks() { # name needle haystack
  if [[ "$3" != *"$2"* ]]; then ok; else bad "$1" "unexpected: $2" "in:         ${3//$'\n'/ | }"; fi
}

# run <case> -- invokes the script against one fixture tree, capturing its
# exit code and combined output.
run() {
  local case="$1"
  set +e
  OUT="$(bash "$SCRIPT" "$FIXTURES/$case" 2>&1)"
  RC=$?
  set -e
}

# ---------------------------------------------------------------------------
# (a) `inherit (pkgs) overlays config;` -> pass
# ---------------------------------------------------------------------------

run inherit-both
eq "inherit-both: exit 0" 0 "$RC"
has "inherit-both: counts the instance" "all 1 package-set instances" "$OUT"

# ---------------------------------------------------------------------------
# (b) the same thing split across two `inherit` statements, on a nixpkgs
#     input that is not `nixpkgs` itself -> pass
# ---------------------------------------------------------------------------

run explicit
eq "explicit: exit 0" 0 "$RC"
has "explicit: counts the instance" "all 1 package-set instances" "$OUT"

# ---------------------------------------------------------------------------
# (c) an instance that takes neither -> fail, naming both and the location
# ---------------------------------------------------------------------------

run bare
eq "bare: exit 1" 1 "$RC"
has "bare: names the file and line" "hosts/linux/example/configuration.nix:3" "$OUT"
has "bare: names overlays" "overlays" "$OUT"
has "bare: names config" "config" "$OUT"
has "bare: suggests the fix" "inherit (pkgs) overlays config;" "$OUT"

# ---------------------------------------------------------------------------
# (d) overlays taken but not config -- the half-fix -> fail, naming only
#     what is missing
# ---------------------------------------------------------------------------

run overlays-only
eq "overlays-only: exit 1" 1 "$RC"
has "overlays-only: names the file" "features/example/default.nix:3" "$OUT"
has "overlays-only: names config" "pkgs' config" "$OUT"
lacks "overlays-only: does not name overlays" "pkgs' overlays config" "$OUT"

# ---------------------------------------------------------------------------
# (d2) the near-miss: both taken, but from `config.nixpkgs` instead of
#      from `pkgs`. The option records what the module system was asked to
#      build, not what the package set in use was built with -> fail, and
#      say which one to read.
# ---------------------------------------------------------------------------

run config-nixpkgs
eq "config-nixpkgs: exit 1" 1 "$RC"
has "config-nixpkgs: names the file" "hosts/linux/example/configuration.nix:3" "$OUT"
has "config-nixpkgs: explains the trap" "records what the module system was asked to build" "$OUT"

# ---------------------------------------------------------------------------
# (e) the expression quoted inside a `defaultText` string is documentation,
#     not an instance -> pass, with nothing counted
# ---------------------------------------------------------------------------

run doc-string
eq "doc-string: exit 0" 0 "$RC"
has "doc-string: counts no instance" "all 0 package-set instances" "$OUT"

# ---------------------------------------------------------------------------
# (f) an exemption marker WITH a reason -> pass, counted as exempt
# ---------------------------------------------------------------------------

run exempt
eq "exempt: exit 0" 0 "$RC"
has "exempt: counts it exempt" "(1 exempt)" "$OUT"

# ---------------------------------------------------------------------------
# (g) the marker alone, with no reason after it, is not an exemption -> fail
# ---------------------------------------------------------------------------

run exempt-no-reason
eq "exempt-no-reason: exit 1" 1 "$RC"
has "exempt-no-reason: names the file" "modules/services/example.nix:4" "$OUT"

# ---------------------------------------------------------------------------
# (h) the real tree passes
# ---------------------------------------------------------------------------

set +e
OUT="$(bash "$SCRIPT" "$ROOT" 2>&1)"
RC=$?
set -e
eq "real tree: exit 0" 0 "$RC"
has "real tree: reports a count" "package-set instances in the module tree" "$OUT"

printf 'check-nixpkgs-instances-test: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
