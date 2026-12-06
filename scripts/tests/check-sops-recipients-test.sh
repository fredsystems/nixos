#!/usr/bin/env bash
#
# check-sops-recipients-test.sh -- hermetic tests for
# scripts/check-sops-recipients.sh.
#
# Each directory under scripts/tests/fixtures/sops-recipients/<case>/ is a
# minimal repo root: a modules/secrets/.sops.yaml and files carrying only
# sops metadata (no real ciphertext -- the check never decrypts). The
# script under test is run for real against each, exactly as it is run
# against the repo root.
#
# Also runs the script against the real tree, so a recipient change
# without `sops updatekeys` fails here rather than only in CI.
#
# No network, no keys, no Nix daemon: runs inside the flake check
# (`.#checks.<system>.sops-recipients`) and the pre-commit hook.
#
# Usage: bash scripts/tests/check-sops-recipients-test.sh   (from anywhere)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/check-sops-recipients.sh"
FIXTURES="$ROOT/scripts/tests/fixtures/sops-recipients"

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

# run <root> -- invokes the script against a root, capturing its exit code
# and combined output.
run() {
    set +e
    OUT="$(bash "$SCRIPT" "$1" 2>&1)"
    RC=$?
    set -e
}

# A YAML file, a binary (JSON) file in a subdirectory, rules in any order.
run "$FIXTURES/ok"
eq "ok: exit 0" 0 "$RC"
has "ok: counts both files" "OK (2 files, 2 rules, 2 recipients)" "$OUT"

run "$FIXTURES/unused-anchor"
eq "unused-anchor: exit 1" 1 "$RC"
has "unused-anchor: names it" "charlie is declared under \`keys:\` but no creation rule uses it" "$OUT"

run "$FIXTURES/unknown-key"
eq "unknown-key: exit 1" 1 "$RC"
has "unknown-key: names the key" "lists age1zzzz" "$OUT"

run "$FIXTURES/unmatched-file"
eq "unmatched-file: exit 1" 1 "$RC"
has "unmatched-file: names the file" "c.yaml matches no creation rule" "$OUT"

run "$FIXTURES/missing-recipient"
eq "missing-recipient: exit 1" 1 "$RC"
has "missing-recipient: names bravo" "a.yaml has not been re-encrypted for bravo" "$OUT"

run "$FIXTURES/extra-recipient"
eq "extra-recipient: exit 1" 1 "$RC"
has "extra-recipient: names charlie" "a.yaml is still encrypted for charlie" "$OUT"

# special.yaml also matches the later catch-all rule, which lists bravo;
# sops uses the first match, so the file is correct with alpha only.
run "$FIXTURES/first-match"
eq "first-match: exit 0" 0 "$RC"

run "$FIXTURES/unused-rule"
eq "unused-rule: exit 1" 1 "$RC"
has "unused-rule: names the rule" "the rule for gone\\.yaml\$ matches no file" "$OUT"

run "$FIXTURES/plaintext"
eq "plaintext: exit 1" 1 "$RC"
has "plaintext: flags the file" "a.yaml has no sops metadata" "$OUT"

run "$FIXTURES/binary-missing"
eq "binary-missing: exit 1" 1 "$RC"
has "binary-missing: reads JSON metadata" "x.bin has not been re-encrypted for bravo" "$OUT"

run "$ROOT"
eq "real tree: exit 0" 0 "$RC"

printf 'check-sops-recipients tests: %d passed, %d failed\n' "$PASS" "$FAIL"
[[ $FAIL -eq 0 ]]
