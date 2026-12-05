#!/usr/bin/env bash
#
# check-sops-least-privilege-test.sh -- hermetic tests for
# scripts/check-sops-least-privilege.sh.
#
# scripts/tests/fixtures/sops-least-privilege/tree/ is a minimal repo
# root: a modules/secrets/.sops.yaml with three anchors (alpha, bravo,
# desk) and files carrying only sops metadata. Each usage/<case>.json is
# what the flake check would compute from the configurations; the script
# under test is run for real against the tree with each one.
#
# The real tree is checked by the `sops-least-privilege` flake check
# itself, which needs every configuration evaluated and so is not run
# here.
#
# Usage: bash scripts/tests/check-sops-least-privilege-test.sh   (from anywhere)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/check-sops-least-privilege.sh"
FIXTURES="$ROOT/scripts/tests/fixtures/sops-least-privilege"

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

run() { # case
    set +e
    OUT="$(bash "$SCRIPT" "$FIXTURES/tree" "$FIXTURES/usage/$1.json" 2>&1)"
    RC=$?
    set -e
}

# Duplicates in a usage list are harmless; the full-access config uses
# less than it can decrypt; zwave/x.bin is not deployable, so nobody
# needs to use it.
run ok
eq "ok: exit 0" 0 "$RC"
has "ok: counts" "OK (3 configurations, 3 deployable files)" "$OUT"

run not-recipient
eq "not-recipient: exit 1" 1 "$RC"
has "not-recipient: rule 1" "alpha uses modules/secrets/svc/b.yaml but is not a recipient of it" "$OUT"

run over-recipient
eq "over-recipient: exit 1" 1 "$RC"
has "over-recipient: rule 2" "alpha is a recipient of modules/secrets/svc/shared.yaml but uses nothing in it" "$OUT"

run full-access-missing
eq "full-access-missing: exit 1" 1 "$RC"
has "full-access-missing: rule 3" "alpha has full access but is not a recipient of modules/secrets/svc/b.yaml" "$OUT"

run no-anchor
eq "no-anchor: exit 1" 1 "$RC"
has "no-anchor: rule 4, config side" "charlie has no anchor" "$OUT"

run orphan-anchor
eq "orphan-anchor: exit 1" 1 "$RC"
has "orphan-anchor: rule 4, anchor side" "anchor bravo in modules/secrets/.sops.yaml matches no configuration" "$OUT"

run missing-file
eq "missing-file: exit 1" 1 "$RC"
has "missing-file: rule 5" "alpha uses modules/secrets/gone.yaml, which is not a deployable sops file" "$OUT"

run not-deployable
eq "not-deployable: exit 1" 1 "$RC"
has "not-deployable: rule 5" "alpha uses modules/secrets/zwave/x.bin, which is not a deployable sops file" "$OUT"

# A sopsFile outside the flake source keeps its store prefix.
run store-path
eq "store-path: exit 1" 1 "$RC"
has "store-path: rule 5" "alpha uses /nix/store/x-source/" "$OUT"

run unknown-full-access
eq "unknown-full-access: exit 1" 1 "$RC"
has "unknown-full-access: names it" "fullAccess names echo" "$OUT"

printf 'check-sops-least-privilege tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
