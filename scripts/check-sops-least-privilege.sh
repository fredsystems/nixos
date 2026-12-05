#!/usr/bin/env bash
#
# check-sops-least-privilege.sh -- verify that every configuration can
# decrypt exactly the sops files it uses, no more and no fewer.
#
# Usage: check-sops-least-privilege.sh ROOT USAGE_JSON
#
# USAGE_JSON is built by the `sops-least-privilege` flake check from every
# nixosConfiguration and darwinConfiguration:
#
#   {
#     "fullAccess": ["Daytona", "maranello"],
#     "configs": { "<name>": ["modules/secrets/<file>.yaml", ...] }
#   }
#
# where each list holds the distinct `sopsFile` of the configuration's
# `config.sops.secrets`, relative to the repo root.
#
# WHY THIS EXISTS
#
# sops-nix's build-time validation checks that each key exists in its
# sopsFile, not that the host can decrypt that file. A secret moved to a
# file the host is not a recipient of builds fine and fails at activation,
# on the host. Rule 1 below is what catches that before a deploy.
#
# The other direction is the point of agent-docs/plans/
# PLAN_11_SECRETS_SPLIT.md: a host that can decrypt a file it does not use
# holds secrets it has no reason to hold. Without rule 2, recipients creep
# back one convenient `updatekeys` at a time.
#
# Configurations are mapped to age keys by name: each anchor under `keys:`
# in modules/secrets/.sops.yaml is named after its configuration.
# Recipients come from each file's embedded (unencrypted) sops metadata, so
# no key is needed to run this. scripts/check-sops-recipients.sh
# separately checks that metadata against the creation rules.
#
# RULES
#
#   1. a configuration uses a file it is not a recipient of;
#   2. a configuration outside fullAccess is a recipient of a deployable
#      file it does not use;
#   3. a fullAccess configuration is not a recipient of every deployable
#      file (the desktops edit every file, which needs decrypting it);
#   4. a configuration has no anchor, or an anchor has no configuration;
#   5. a used file does not exist, or is not a deployable file.
#
# Deployable files are the *.yaml files under modules/secrets/ other than
# .sops.yaml. Anything else there (the Z-Wave NVM backups) is restore
# material that no configuration deploys, and is not checked here.
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "usage: $0 ROOT USAGE_JSON" >&2
  exit 2
fi

ROOT="$1"
USAGE_JSON="$2"
SECRETS_DIR="$ROOT/modules/secrets"
SOPS_YAML="$SECRETS_DIR/.sops.yaml"

for tool in yq jq find; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "error: required tool not on PATH: $tool" >&2
    echo "hint: run via 'nix build .#checks.\${system}.sops-least-privilege'" >&2
    exit 1
  }
done

for f in "$SOPS_YAML" "$USAGE_JSON"; do
  if [[ ! -f $f ]]; then
    echo "error: $f not found" >&2
    exit 1
  fi
done

anchors_json="$(
  yq -o=json '[.keys[] | {"name": (anchor // .), "key": .}]' "$SOPS_YAML"
)"

# Deployable file (repo-relative) -> embedded recipient keys.
files_json="{}"
while IFS= read -r -d '' path; do
  rel="modules/secrets/${path#"$SECRETS_DIR"/}"
  embedded="$(yq -o=json '[.sops.age[]?.recipient] | unique' "$path")"
  files_json="$(
    jq --arg path "$rel" --argjson embedded "$embedded" '. + {($path): $embedded}' <<<"$files_json"
  )"
done < <(find "$SECRETS_DIR" -type f -name '*.yaml' ! -name .sops.yaml -print0 | sort -z)

messages_json="$(
  jq -n \
    --argjson anchors "$anchors_json" \
    --argjson files "$files_json" \
    --slurpfile usage "$USAGE_JSON" \
    '
    $usage[0] as $u
    | ($anchors | map({(.name): .key}) | add // {}) as $key_of
    | ($files | keys) as $deployable
    | [
        $u.configs | to_entries[]
        | .key as $name
        | (.value | unique) as $used
        | $key_of[$name] as $key
        | if $key == null then
            ["\($name) has no anchor in modules/secrets/.sops.yaml -- add its age key, named after the configuration."]
          else
            ([$deployable[] | select(. as $f | $files[$f] | index($key))]) as $recipient_of
            | ($used - $deployable | map(
                "\($name) uses \(.), which is not a deployable sops file (a *.yaml under modules/secrets/ other than .sops.yaml)."
              ))
            + (($used - ($used - $deployable)) - $recipient_of | map(
                "\($name) uses \(.) but is not a recipient of it -- add \($name) to its creation rule and run sops updatekeys, or the host fails at activation."
              ))
            + (if ($u.fullAccess | index($name)) then
                ($deployable - $recipient_of | map(
                  "\($name) has full access but is not a recipient of \(.) -- add it to that creation rule and run sops updatekeys."
                ))
              else
                ($recipient_of - $used | map(
                  "\($name) is a recipient of \(.) but uses nothing in it -- remove \($name) from that creation rule and run sops updatekeys."
                ))
              end)
          end
      ] | add // []
    | . + ($anchors | map(.name) - ($u.configs | keys) | map(
        "anchor \(.) in modules/secrets/.sops.yaml matches no configuration -- rename it to its configuration'"'"'s name, or remove it."
      ))
    | . + ($u.fullAccess - ($u.configs | keys) | map(
        "fullAccess names \(.), which is not a configuration."
      ))
    '
)"

if [[ "$(jq 'length' <<<"$messages_json")" -gt 0 ]]; then
  echo "sops least privilege FAILED:" >&2
  echo "" >&2
  jq -r '.[] | "  - " + .' <<<"$messages_json" >&2
  echo "" >&2
  echo "See agent-docs/plans/PLAN_11_SECRETS_SPLIT.md." >&2
  exit 1
fi

echo "sops least privilege OK ($(jq '.configs | length' "$USAGE_JSON") configurations, $(jq 'length' <<<"$files_json") deployable files)"
