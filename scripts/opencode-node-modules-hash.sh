#!/usr/bin/env bash
# Verify the opencode node_modules fixed-output hash for the pinned release,
# and record the real one when upstream's is stale.
#
# Upstream keeps the hash per system in nix/hashes.json, updated by a bot PR
# that is not always merged before a release is tagged. This builds upstream's
# node_modules using THIS repo's complete flake.lock, including opencode/nixpkgs,
# against a fake hash, so `bun install` really runs with the locked toolchain
# and the mismatch's "got:" hash is the real one. Real hashes are written to
# flake/lib/opencode-node-modules-hashes.json, which
# flake/lib/opencode-overlay.nix applies.
#
# The node_modules derivation runs `bun install` for the build platform, so a
# system's hash can only be computed on a machine of that system.
#
# Usage:
#   opencode-node-modules-hash.sh [update]
#       compute + record for this machine's system.
#   opencode-node-modules-hash.sh compute [SYSTEM]
#       Build node_modules for SYSTEM (default: this machine's) and print the
#       real hash on stdout. Progress goes to stderr.
#   opencode-node-modules-hash.sh record SYSTEM HASH
#       Record HASH for SYSTEM, keyed by both OpenCode and nixpkgs revisions.
#   opencode-node-modules-hash.sh desktop-compute [SYSTEM]
#       Fetch the desktop's Cargo git sources and Ghostty Zig package cache
#       with fake hashes and print the real ones as JSON on stdout.
#   opencode-node-modules-hash.sh desktop-record FILE
#       Record desktop-compute's JSON from FILE, keyed by the OpenCode revision.
#   opencode-node-modules-hash.sh desktop-update
#       desktop-compute + desktop-record on this machine.
#
# The desktop hashes come from the same upstream nix/hashes.json and go stale
# the same way. They are plain fetches, so unlike node_modules they are the
# same on every system and do not depend on the toolchain. They are computed
# from flake/lib/opencode-overlay.nix's desktop package, so the Zig and
# Ghostty archives it feeds them use the overlay's pinned hashes.
#
# `relock` advances only opencode/nixpkgs when upstream's release lock has a
# Bun outside package.json's `^packageManager` range on any deployed system
# (flake/lib/opencode-bun.nix decides). `identity` prints the two locked
# revisions that determine the dependency hash (also used by CI's skip gate).
# Requires nix and jq.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
lock_file="$repo_root/flake.lock"
hashes_file="$repo_root/flake/lib/opencode-node-modules-hashes.json"
flake_expr="builtins.getFlake $(jq -Rn --arg path "$repo_root" '$path')"
bun_nix="$(jq -Rn --arg path "$repo_root/flake/lib/opencode-bun.nix" '$path')"
overlay_nix="$(jq -Rn --arg path "$repo_root/flake/lib/opencode-overlay.nix" '$path')"
sri_re='^sha256-[A-Za-z0-9+/=]+$'

log() { printf '%s\n' "$*" >&2; }
die() {
  log "ERROR: $*"
  exit 1
}

locked() {
  jq -r --arg field "$1" '.nodes[.nodes.root.inputs.opencode].locked[$field]' "$lock_file"
}

package_expr() {
  case "$1" in
    x86_64-linux | aarch64-linux | aarch64-darwin) ;;
    *) die "unsupported system: $1" ;;
  esac
  printf '(%s).inputs.opencode.packages.%s.opencode' "$flake_expr" "$1"
}

identity() {
  nix eval --impure --json --expr "let f = ($flake_expr); in {
    rev = f.inputs.opencode.rev;
    nixpkgsRev = f.inputs.opencode.inputs.nixpkgs.rev;
  }"
}

# Bun compatibility of the locked opencode/nixpkgs for every deployed system,
# judged by flake/lib/opencode-bun.nix (the same rule the overlay asserts).
bun_status() {
  nix eval --impure --json --expr "let
    f = ($flake_expr);
    p = f.inputs.opencode.inputs.nixpkgs;
    check = system: import (/. + $bun_nix) {
      inherit (p) lib;
      inherit (p.lib.importJSON (f.inputs.opencode + \"/package.json\")) packageManager;
      inherit (p.legacyPackages.\${system}) bun;
    };
    systems = [ \"x86_64-linux\" \"aarch64-darwin\" ];
    results = map check systems;
  in {
    range = (builtins.head results).range;
    bun = builtins.listToAttrs (map (s: { name = s; value = (check s).version; }) systems);
    compatible = builtins.all (r: r.compatible) results;
  }"
}

relock() {
  local status
  status="$(bun_status)"
  if [[ $(jq -r .compatible <<<"$status") != true ]]; then
    log "OpenCode's locked Bun does not satisfy its packageManager pin: $(jq -c . <<<"$status")"
    log "Updating only opencode/nixpkgs."
    nix flake update --flake "$repo_root" opencode/nixpkgs >&2
    status="$(bun_status)"
  fi
  [[ $(jq -r .compatible <<<"$status") == true ]] ||
    die "opencode/nixpkgs still does not provide a Bun OpenCode accepts: $(jq -c . <<<"$status")"
  log "OpenCode Bun is compatible: $(jq -c . <<<"$status")"
}

current_system() {
  nix eval --impure --raw --expr builtins.currentSystem
}

upstream_hash() {
  nix eval --impure --raw --expr "($(package_expr "$1")).node_modules.outputHash"
}

compute() {
  local system="$1" expected got
  expected="$(upstream_hash "$system")"
  log "Building locked OpenCode node_modules for $system (upstream hash $expected)"

  # A fixed-output path depends only on its name and declared hash, not on
  # the Bun that produced it. Building with upstream's hash would let a path
  # already in the store or a substituter (Attic) stand in for a real install
  # with this toolchain. The fake hash has no valid path anywhere, so the
  # install always runs, and its "got:" is the real hash.
  build_log="$(mktemp)"
  trap 'rm -f "$build_log"' EXIT
  if nix build --impure --no-link --print-build-logs --expr "let
      f = ($flake_expr);
    in ($(package_expr "$system")).node_modules.override {
      hash = f.inputs.opencode.inputs.nixpkgs.lib.fakeHash;
    }" 2>&1 | tee "$build_log" >&2; then
    die "node_modules for $system built with a fake hash; cannot determine the real one"
  fi

  got="$(grep -oE 'got: +sha256-[A-Za-z0-9+/=]+' "$build_log" | tail -n1)"
  got="${got##* }"
  [[ -n $got ]] || die "node_modules build for $system failed for a reason other than a hash mismatch"
  if [[ $got == "$expected" ]]; then
    log "Upstream hash for $system is correct."
  else
    log "Upstream hash for $system is stale; real hash is $got"
  fi
  printf '%s\n' "$got"
}

record() {
  local system="$1" hash="$2" rev nixpkgs_rev tmp
  [[ $hash =~ $sri_re ]] || die "not an SRI sha256 hash: '$hash'"
  rev="$(locked rev)"
  nixpkgs_rev="$(identity | jq -r .nixpkgsRev)"

  tmp="$(mktemp)"
  jq --arg rev "$rev" --arg nixpkgsRev "$nixpkgs_rev" --arg system "$system" --arg hash "$hash" '
    .nodeModules[$system] = {rev: $rev, nixpkgsRev: $nixpkgsRev, hash: $hash}
  ' "$hashes_file" >"$tmp"
  mv "$tmp" "$hashes_file"
  log "Recorded $system for opencode $rev: $(jq -c . "$hashes_file")"
}

desktop_expr() {
  package_expr "$1" >/dev/null
  printf '(let f = (%s); in ((f.inputs.opencode.inputs.nixpkgs.legacyPackages.%s.extend (import (/. + %s) f.inputs)).opencode-desktop))' \
    "$flake_expr" "$1" "$overlay_nix"
}

# Build a fixed-output derivation declared with lib.fakeHash and print the real
# hash from its mismatch. Only a mismatch reported for NAME counts: a stale
# hash on one of its inputs fails the same way, under that input's name.
fod_hash() {
  local expr="$1" name="$2" fod_log line hit=false got=""
  fod_log="$(mktemp)"
  if nix build --impure --no-link --print-build-logs --expr "$expr" 2>&1 | tee "$fod_log" >&2; then
    rm -f "$fod_log"
    die "$name built with a fake hash; cannot determine the real one"
  fi
  # Plain bash, not awk: the self-hosted runners only have what the workflow
  # provides (coreutils, grep, git, jq, nix).
  while IFS= read -r line; do
    if [[ $line == *'hash mismatch in fixed-output derivation'* ]]; then
      if [[ $line == *"-$name.drv'"* ]]; then hit=true; else hit=false; fi
    elif [[ $hit == true && $line =~ got:\ +(sha256-[A-Za-z0-9+/=]+) ]]; then
      got="${BASH_REMATCH[1]}"
      break
    fi
  done <"$fod_log"
  rm -f "$fod_log"
  [[ -n $got ]] || die "$name failed for a reason other than its own hash mismatch"
  printf '%s\n' "$got"
}

desktop_compute() {
  local desktop meta key id name hash cargo='{}'
  desktop="$(desktop_expr "$1")"
  meta="$(nix eval --impure --json --expr "let u = ($desktop).passthru.updaters; in {
    git = map (m: m // { name = u.cargoGit.\${m.key}.name; }) u.cargoGitMeta;
    zigCache = u.ghosttyVtZigCache.name;
  }")"
  while IFS=$'\t' read -r key id name; do
    log "Fetching desktop Cargo git source $id"
    hash="$(fod_hash "($desktop).passthru.updaters.cargoGit.\"$key\"" "$name")"
    cargo="$(jq --arg id "$id" --arg hash "$hash" '.[$id] = $hash' <<<"$cargo")"
  done < <(jq -r '.git[] | [.key, .id, .name] | @tsv' <<<"$meta")
  log "Fetching the desktop's Ghostty Zig package cache"
  hash="$(fod_hash "($desktop).passthru.updaters.ghosttyVtZigCache" "$(jq -r .zigCache <<<"$meta")")"
  jq -n --argjson cargoGit "$cargo" --arg cache "$hash" '{cargoGit: $cargoGit, ghosttyVtZigCache: $cache}'
}

desktop_record() {
  local file="$1" rev tmp
  jq -e --arg re "$sri_re" '
    keys == ["cargoGit", "ghosttyVtZigCache"]
    and (.cargoGit | type == "object" and all(.[]; type == "string" and test($re)))
    and (.ghosttyVtZigCache | type == "string" and test($re))
  ' "$file" >/dev/null || die "not a desktop hash record: $file"
  rev="$(locked rev)"

  tmp="$(mktemp)"
  jq --arg rev "$rev" --slurpfile desktop "$file" '.desktop = {rev: $rev} + $desktop[0]' "$hashes_file" >"$tmp"
  mv "$tmp" "$hashes_file"
  log "Recorded desktop hashes for opencode $rev: $(jq -c .desktop "$hashes_file")"
}

cmd="${1:-update}"
case "$cmd" in
  relock) relock ;;
  identity) identity ;;
  update)
    system="$(current_system)"
    record "$system" "$(compute "$system")"
    ;;
  compute)
    compute "${2:-$(current_system)}"
    ;;
  record)
    [[ $# -eq 3 ]] || die "usage: $0 record SYSTEM HASH"
    record "$2" "$3"
    ;;
  desktop-compute)
    desktop_compute "${2:-$(current_system)}"
    ;;
  desktop-record)
    [[ $# -eq 2 ]] || die "usage: $0 desktop-record FILE"
    desktop_record "$2"
    ;;
  desktop-update)
    desktop_json="$(mktemp)"
    trap 'rm -f "$desktop_json"' EXIT
    desktop_compute "$(current_system)" >"$desktop_json"
    desktop_record "$desktop_json"
    ;;
  *)
    die "unknown command '$cmd' (expected relock, identity, update, compute, record, desktop-compute, desktop-record or desktop-update)"
    ;;
esac
