#!/usr/bin/env bash
#
# check-sops-recipients.sh -- verify that every sops-encrypted file under
# modules/secrets/ is encrypted for exactly the recipients its creation
# rule in modules/secrets/.sops.yaml names.
#
# Usage: check-sops-recipients.sh [ROOT]   (ROOT defaults to the repo root)
#
# WHY THIS EXISTS
#
# Adding or removing a recipient in .sops.yaml does nothing to the files
# already encrypted: each one has to be re-encrypted with
# `sops updatekeys <file>`. Nothing enforced that. Miss it and a host fails
# to decrypt at deploy time, on real hardware, instead of at review time.
# With secrets split into one file per concern (agent-docs/plans/
# PLAN_11_SECRETS_SPLIT.md) there are many files and many rules, so this
# loops over all of them.
#
# KEY INSIGHT
#
# sops embeds the recipient list it actually encrypted for in the file's
# own (unencrypted) metadata -- `sops.age[].recipient`. No decryption key
# is needed to read it, so this check runs anywhere, including CI runners
# that hold none of the private keys.
#
# WHAT IS CHECKED
#
#   1. every age key declared under `keys:` is used by at least one rule
#      (an unused anchor is a host that can decrypt nothing);
#   2. every key a rule lists is declared under `keys:`;
#   3. every file under modules/secrets/ other than .sops.yaml and *.nix
#      is matched by a rule. The rule is the FIRST whose path_regex matches
#      the path relative to modules/secrets/, as sops picks it;
#   4. each file's embedded recipients equal its rule's keys (YAML metadata
#      for *.yaml, JSON for anything else -- sops' binary format);
#   5. every rule matches at least one file (a stale rule is a recipient
#      set nobody can see the effect of).
#
# Path regexes are evaluated by jq (Oniguruma), sops uses Go's regexp. The
# patterns in .sops.yaml are plain suffix matches that mean the same in
# both; keep them that way.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
SECRETS_DIR="$ROOT/modules/secrets"
SOPS_YAML="$SECRETS_DIR/.sops.yaml"

# The flake check and the pre-commit hook supply these via runtimeInputs; a
# human running this bare needs `nix develop`.
for tool in yq jq find; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "error: required tool not on PATH: $tool" >&2
    echo "hint: run inside 'nix develop', or via 'nix build .#checks.\${system}.sops-recipients'" >&2
    exit 1
  }
done

if [[ ! -f $SOPS_YAML ]]; then
  echo "error: $SOPS_YAML not found" >&2
  exit 1
fi

# name -> age key, as declared under `keys:`. An entry with no YAML anchor
# is named by its own key, which keeps the messages readable.
anchors_json="$(
  yq -o=json '[.keys[] | {"name": (anchor // .), "key": .}]' "$SOPS_YAML"
)"

# Every rule in order, with the keys of all its key_groups (sops OR-groups;
# a stray second group must be covered too).
rules_json="$(
  yq -o=json '
    [
      .creation_rules[]
      | {"regex": .path_regex, "keys": ([.key_groups[]?.age[]?] | unique)}
    ]
  ' "$SOPS_YAML"
)"

# Every candidate file with the recipients embedded in it. A file with no
# sops metadata gets null, reported below as not encrypted.
files_json="[]"
while IFS= read -r -d '' path; do
  rel="${path#"$SECRETS_DIR"/}"
  case "$rel" in
    *.yaml) fmt=yaml ;;
    *) fmt=json ;;
  esac
  if embedded="$(yq -p="$fmt" -o=json 'if has("sops") then [.sops.age[]?.recipient] | unique else null end' "$path" 2>/dev/null)"; then
    :
  else
    embedded=null
  fi
  files_json="$(
    jq --arg path "$rel" --argjson embedded "$embedded" \
      '. + [{"path": $path, "embedded": $embedded}]' <<<"$files_json"
  )"
done < <(find "$SECRETS_DIR" -type f ! -name .sops.yaml ! -name '*.nix' -print0 | sort -z)

messages_json="$(
  jq -n \
    --argjson anchors "$anchors_json" \
    --argjson rules "$rules_json" \
    --argjson files "$files_json" \
    '
    def name_for($key):
      (($anchors[] | select(.key == $key) | .name) // $key);
    def names($keys): $keys | map(name_for(.)) | join(", ");

    ($anchors | map(.key)) as $anchor_keys
    | ($rules | map(.keys[]) | unique) as $used_keys
    | [
        $files[]
        | . as $f
        | ([range(0; $rules | length) | select(. as $i | $f.path | test($rules[$i].regex))] | first) as $rule
        | $f + {"rule": $rule}
      ] as $matched
    | (
        ($anchor_keys - $used_keys | map(
          ".sops.yaml: \(name_for(.)) is declared under `keys:` but no creation rule uses it -- add it to a rule or remove the anchor."
        ))
        + ([$rules | to_entries[] | .value.regex as $re | .value.keys[] | select(IN($anchor_keys[]) | not) | {re: $re, key: .}] | map(
          ".sops.yaml: the rule for \(.re) lists \(.key), which is not declared under `keys:` -- declare it as an anchor or remove it."
        ))
        + ($matched | map(select(.rule == null) |
          "\(.path) matches no creation rule in .sops.yaml -- add one, or move the file."
        ))
        + ($matched | map(select(.rule != null and .embedded == null) |
          "\(.path) has no sops metadata -- it is not sops-encrypted. Never commit plaintext here."
        ))
        + ($matched | map(select(.rule != null and .embedded != null)
            | . as $f
            | $rules[$f.rule] as $r
            | (($r.keys - $f.embedded) | map(
                "\($f.path) has not been re-encrypted for \(name_for(.)) -- the rule for \($r.regex) lists it but the file does not. Run: sops updatekeys modules/secrets/\($f.path)"
              ))
              + (($f.embedded - $r.keys) | map(
                "\($f.path) is still encrypted for \(name_for(.)), which the rule for \($r.regex) does not list -- run sops updatekeys modules/secrets/\($f.path), or restore the recipient if this was accidental."
              ))
          ) | add // [])
        + ([range(0; $rules | length)] - ($matched | map(.rule) | unique) | map(
          ".sops.yaml: the rule for \($rules[.].regex) matches no file -- remove it, or restore the file it was for."
        ))
      )
    '
)"

if [[ "$(jq 'length' <<<"$messages_json")" -gt 0 ]]; then
  echo "sops recipient consistency FAILED:" >&2
  echo "" >&2
  jq -r '.[] | "  - " + .' <<<"$messages_json" >&2
  echo "" >&2
  echo "See agent-docs/SOPS_AGE_KEY_ROTATION.md." >&2
  exit 1
fi

echo "sops recipient consistency OK ($(jq 'length' <<<"$files_json") files, $(jq 'length' <<<"$rules_json") rules, $(jq 'length' <<<"$anchors_json") recipients)"
