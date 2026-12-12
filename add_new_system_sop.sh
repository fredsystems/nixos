#!/usr/bin/env bash

# Stop at the first failure: the last step deletes the SSH keys, which must
# never happen after the age key failed to generate.
set -euo pipefail

echo "Generate new age keys for sops"
mkdir -p ~/.config/sops/age
nix shell nixpkgs#age -c age-keygen -o ~/.config/sops/age/keys.txt

echo "Remove old SSH keys"
# Best effort: fails when no agent is running, which is fine here.
ssh-add -D || true
rm -rf ~/.ssh/id_rsa ~/.ssh/id_rsa.pub ~/.ssh/id_ed25519 ~/.ssh/id_ed25519.pub ~/.ssh/authorized_keys
