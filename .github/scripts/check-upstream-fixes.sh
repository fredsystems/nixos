#!/usr/bin/env bash
#
# check-upstream-fixes.sh
#
# Walks .github/tracked-upstream-fixes.json and decides, for each not-yet-done
# entry, whether the upstream fix we are waiting on has landed in a way that
# lets us revert the corresponding local workaround.
#
# Output: a JSON array (to stdout) of the entries that are now RESOLVED, each
# annotated with the evidence that resolved it. Diagnostics go to stderr.
#
# Requires: gh (authenticated), jq. Both are present on github-hosted runners.
#
# Exit codes:
#   0  every entry was checked (regardless of whether anything resolved)
#   1  usage / environment / manifest error
#   2  at least one entry could not be checked (API or eval failure); the
#      resolved array is still printed, but it is incomplete
#
# "Could not check" is never folded into "not resolved yet". It used to be:
# every lookup ended `2>/dev/null || true`, so one failed API call on the
# only open entry resolved zero entries and track-upstream-fixes.yaml closed
# the sticky issue, claiming every workaround had been reverted. Exiting 2
# fails the workflow's checker step, so nothing after it touches the issue.
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
MANIFEST="${1:-$REPO_ROOT/.github/tracked-upstream-fixes.json}"

if [[ ! -f "$MANIFEST" ]]; then
  echo "error: manifest not found: $MANIFEST" >&2
  exit 1
fi

for bin in gh jq; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    echo "error: required tool not found: $bin" >&2
    exit 1
  fi
done

# Compare two semver-ish strings (strip leading v). Echoes "ge" if $1 >= $2.
semver_ge() {
  local a="${1#v}" b="${2#v}"
  local hi
  hi="$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n1)"
  [[ "$hi" == "$a" ]] && echo "ge" || echo "lt"
}

errors=0
record_error() {
  echo "  ERROR: $*" >&2
  errors=$((errors + 1))
}

# `gh api` that keeps "not found" apart from every other failure. Prints the
# response and returns 0; returns 4 on HTTP 404; otherwise prints gh's error
# to stderr and returns 1.
gh_get() {
  local out err rc=0
  err="$(mktemp)"
  out="$(gh api "$@" 2>"$err")" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    rm -f "$err"
    printf '%s' "$out"
    return 0
  fi
  if grep -q 'HTTP 404' "$err"; then
    rm -f "$err"
    return 4
  fi
  sed 's/^/  gh: /' "$err" >&2
  rm -f "$err"
  return 1
}

# Latest *release* tag for a repo (falls back to newest tag if no releases).
# Echoes the tag, or "" when the repo genuinely has neither; returns 1 when
# the lookup itself failed.
latest_release_tag() {
  local repo="$1" tag="" rc=0
  tag="$(gh_get "repos/$repo/releases/latest" --jq '.tag_name // ""')" || rc=$?
  case "$rc" in
    0) ;;
    4) tag="" ;; # no releases: fall back to tags
    *) return 1 ;;
  esac
  if [[ -z "$tag" ]]; then
    tag="$(gh_get "repos/$repo/tags" --jq '.[0].name // ""')" || return 1
  fi
  echo "$tag"
}

# Is `base` an ancestor of (or equal to) `head` in `repo`?
#   compare base...head -> status "ahead"/"identical" means head contains base.
# Returns 0 contained, 1 not contained, 2 when the comparison failed
# (including a 404: one of the commits is unknown, which is a manifest or
# lock problem, not "not landed yet").
commit_contained() {
  local repo="$1" base="$2" head="$3" status
  status="$(gh_get "repos/$repo/compare/$base...$head" --jq '.status')" || return 2
  case "$status" in
    ahead | identical) return 0 ;;
    behind | diverged) return 1 ;;
    *)
      echo "  gh: unexpected compare status '$status'" >&2
      return 2
      ;;
  esac
}

# Version of a package as it resolves in THIS repo's pinned nixpkgs, via the
# flake. `host` selects which nixosConfiguration (hence which channel) to read
# from -- e.g. a stable host for the stable channel. Echoes the version;
# returns 1 when the evaluation fails.
pkg_version_in_pin() {
  local host="$1" pkg="$2"
  nix eval --raw --no-warn-dirty \
    ".#nixosConfigurations.${host}.pkgs.${pkg}.version"
}

# Is a PR merged in `repo`? Echoes the merge commit sha, or "" if not merged;
# returns 1 when the lookup failed.
pr_merge_commit() {
  local repo="$1" num="$2"
  gh_get "repos/$repo/pulls/$num" \
    --jq 'if .merged then .merge_commit_sha else "" end'
}

# The revision this repo currently pins for one of OUR root flake inputs,
# read from flake.lock. `input` is the root input name (e.g. "nixpkgs" for
# unstable, "nixpkgs-stable" for stable, "catppuccin"). Echoes the rev or "".
#
# Resolved through `.nodes.root.inputs`, NOT by looking up `.nodes[$input]`
# directly. A flake.lock node name is not the input name: it is a globally
# unique key, and the bare name is claimed by whichever input registered it
# first, which is often a TRANSITIVE dependency. In this lock file
# `.nodes.nixpkgs` is catppuccin's nixpkgs tarball
# (044bfe75, a nixos release tarball), while our own unstable nixpkgs is
# `.nodes.nixpkgs_12`. The direct lookup therefore answered "does the fix
# exist in catppuccin's pinned nixpkgs", which drifts independently of ours
# and is not what any revert decision depends on.
#
# It failed silently in both directions: a fix present in their pin but not
# ours reads as ready to revert, and vice versa. `nixpkgs-stable` happened to
# agree at the time this was found -- `nixpkgs-stable` and `nixpkgs-stable_2`
# pointed at the same rev -- which is exactly the kind of coincidence that
# makes this sort of bug survive review.
pinned_input_rev() {
  local input="$1"
  jq -r --arg n "$input" '
    .nodes.root.inputs[$n] as $node
    | if $node == null then empty
      else (.nodes[$node].locked.rev // empty)
      end
  ' "$REPO_ROOT/flake.lock"
}

results='[]'

# Not-done entries, read up front: a `done < <(jq ...)` would hide a jq
# failure, and an unreadable manifest would look like "nothing open".
entries="$(jq -c '.fixes[] | select(.done != true)' "$MANIFEST")"

while IFS= read -r entry; do
  [[ -n "$entry" ]] || continue
  id="$(jq -r '.id' <<<"$entry")"
  repo="$(jq -r '.repo' <<<"$entry")"
  check="$(jq -r '.check' <<<"$entry")"

  echo "::group::checking $id ($check on $repo)" >&2

  resolved=false
  evidence=""

  # An entry whose fix is not known yet (fix_commit / min_version left null
  # on purpose) is BLOCKED, never resolved, and has nothing to look up.
  # pkgs-min-version handles its own null min_version below.
  blocked_on=""
  case "$check" in
    release-contains-commit | nixpkgs-pin-contains-commit | flake-input-port-contains-commit)
      [[ -n "$(jq -r '.fix_commit // empty' <<<"$entry")" ]] || blocked_on=fix_commit
      ;;
    release-min-version)
      [[ -n "$(jq -r '.min_version // empty' <<<"$entry")" ]] || blocked_on=min_version
      ;;
  esac
  if [[ -n "$blocked_on" ]]; then
    echo "  BLOCKED: $blocked_on not set yet (the upstream fix is not known)" >&2
    echo "::endgroup::" >&2
    continue
  fi

  case "$check" in
    release-contains-commit)
      fix_commit="$(jq -r '.fix_commit' <<<"$entry")"
      if ! tag="$(latest_release_tag "$repo")"; then
        record_error "could not look up the latest release of $repo"
      elif [[ -z "$tag" ]]; then
        echo "  no release/tag found for $repo; skipping" >&2
      else
        rc=0
        commit_contained "$repo" "$fix_commit" "$tag" || rc=$?
        case "$rc" in
          0)
            resolved=true
            evidence="latest release \`$tag\` contains fix commit \`${fix_commit:0:12}\`"
            ;;
          1) echo "  latest release $tag does NOT yet contain $fix_commit" >&2 ;;
          *) record_error "could not compare ${fix_commit:0:12} with $tag in $repo" ;;
        esac
      fi
      ;;

    release-min-version)
      min_version="$(jq -r '.min_version' <<<"$entry")"
      if ! tag="$(latest_release_tag "$repo")"; then
        record_error "could not look up the latest release of $repo"
      elif [[ -z "$tag" ]]; then
        echo "  no release/tag found for $repo; skipping" >&2
      elif [[ "$(semver_ge "$tag" "$min_version")" == "ge" ]]; then
        resolved=true
        evidence="latest release \`$tag\` >= required \`$min_version\`"
      else
        echo "  latest release $tag < $min_version" >&2
      fi
      ;;

    issue-closed)
      issue="$(jq -r '.issue' <<<"$entry")"
      if ! state="$(gh_get "repos/$repo/issues/$issue" --jq '.state')"; then
        record_error "could not read the state of $repo#$issue"
      elif [[ "$state" == "closed" ]]; then
        resolved=true
        evidence="issue #$issue is closed"
      elif [[ "$state" == "open" ]]; then
        echo "  issue #$issue state=$state" >&2
      else
        record_error "unexpected state '$state' for $repo#$issue"
      fi
      ;;

    pkgs-min-version)
      # Channel-aware: resolves only when the package version actually present
      # in our PINNED nixpkgs (read via the flake on `host`) is >= min_version.
      # This is the only honest signal for "the fix has landed in a channel we
      # install" -- a merged PR or a closed issue does NOT mean it's installable.
      #
      # `min_version` may legitimately be null when we know a fix is coming but
      # not yet which release carries it. In that case the entry is BLOCKED, not
      # resolved, and we additionally check the upstream PR/issue so the log
      # nudges us to fill in the version once it merges.
      min_version="$(jq -r '.min_version // empty' <<<"$entry")"
      pkg="$(jq -r '.package' <<<"$entry")"
      host="$(jq -r '.eval_host' <<<"$entry")"
      if [[ -z "$min_version" ]]; then
        echo "  BLOCKED: min_version not set yet for $pkg (waiting to learn which release carries the fix)" >&2
        # Surface upstream PR state if one is recorded, as a reminder.
        pr="$(jq -r '.upstream_pr // empty' <<<"$entry")"
        if [[ -n "$pr" ]]; then
          if ! merge="$(pr_merge_commit "$repo" "$pr")"; then
            record_error "could not read the state of $repo PR #$pr"
          elif [[ -n "$merge" ]]; then
            echo "  NOTE: upstream PR #$pr is MERGED (${merge:0:12}). Find the first nixpkgs nix release carrying it and set min_version." >&2
          else
            echo "  upstream PR #$pr not merged yet." >&2
          fi
        fi
      else
        if ! cur="$(pkg_version_in_pin "$host" "$pkg")" || [[ -z "$cur" ]]; then
          record_error "could not evaluate $pkg version on host $host"
        elif [[ "$(semver_ge "$cur" "$min_version")" == "ge" ]]; then
          resolved=true
          evidence="pinned \`$pkg\` is \`$cur\` (>= required \`$min_version\`) on \`$host\`"
        else
          echo "  pinned $pkg is $cur on $host (< $min_version)" >&2
        fi
      fi
      ;;

    nixpkgs-pin-contains-commit)
      # Channel-aware, for module-level nixpkgs changes that have no single
      # package version to gate on (e.g. a NixOS module fix). Resolved when the
      # `fix_commit` is contained in the nixpkgs revision THIS repo pins
      # (read from flake.lock). `pin_node` selects which nixpkgs input:
      # "nixpkgs" (unstable) or "nixpkgs-stable". The workaround can be reverted
      # only once every channel that needs it has the commit, so for a fix the
      # servers need, gate on the stable node.
      fix_commit="$(jq -r '.fix_commit' <<<"$entry")"
      pin_node="$(jq -r '.pin_node // "nixpkgs"' <<<"$entry")"
      pin_rev="$(pinned_input_rev "$pin_node")"
      if [[ -z "$pin_rev" ]]; then
        record_error "could not read $pin_node rev from flake.lock"
      else
        rc=0
        commit_contained "$repo" "$fix_commit" "$pin_rev" || rc=$?
        case "$rc" in
          0)
            resolved=true
            evidence="pinned \`$pin_node\` (\`${pin_rev:0:12}\`) contains fix commit \`${fix_commit:0:12}\`"
            ;;
          1) echo "  pinned $pin_node (${pin_rev:0:12}) does NOT yet contain ${fix_commit:0:12}" >&2 ;;
          *) record_error "could not compare ${fix_commit:0:12} with ${pin_rev:0:12} in $repo" ;;
        esac
      fi
      ;;

    flake-input-port-contains-commit)
      # For inputs that vendor OTHER repos via a pinned sources file rather
      # than a flake input of their own -- e.g. catppuccin/nix, which pins
      # every theme port (catppuccin/<port>) in pkgs/sources.json. Resolved
      # when the port rev recorded in that file, AT THE REV OUR flake.lock
      # PINS for `pin_node`, contains `fix_commit` (a commit in `repo`, the
      # port's own repository). A fix merged to the port's main is not enough:
      # it only reaches us once the input bumps its sources file AND we bump
      # our lock. Any missing piece leaves the entry BLOCKED, never resolved.
      fix_commit="$(jq -r '.fix_commit' <<<"$entry")"
      pin_node="$(jq -r '.pin_node' <<<"$entry")"
      sources_repo="$(jq -r '.sources_repo' <<<"$entry")"
      sources_path="$(jq -r '.sources_path' <<<"$entry")"
      port="$(jq -r '.port' <<<"$entry")"
      pin_rev="$(pinned_input_rev "$pin_node")"
      port_rev=""
      sources=""
      if [[ -z "$pin_rev" ]]; then
        record_error "could not read $pin_node rev from flake.lock"
      elif ! sources="$(gh_get "repos/$sources_repo/contents/$sources_path?ref=$pin_rev" --jq '.content' |
        base64 -d)"; then
        record_error "could not read $sources_repo:$sources_path@${pin_rev:0:12}"
      elif ! port_rev="$(jq -r --arg p "$port" '.[$p].rev // empty' <<<"$sources")" ||
        [[ -z "$port_rev" ]]; then
        record_error "no $port rev in $sources_repo:$sources_path@${pin_rev:0:12}"
      else
        rc=0
        commit_contained "$repo" "$fix_commit" "$port_rev" || rc=$?
        case "$rc" in
          0)
            resolved=true
            evidence="pinned \`$pin_node\` (\`${pin_rev:0:12}\`) pins \`$port\` at \`${port_rev:0:12}\`, which contains fix commit \`${fix_commit:0:12}\`"
            ;;
          1) echo "  pinned $pin_node (${pin_rev:0:12}) pins $port at ${port_rev:0:12}, which does NOT yet contain ${fix_commit:0:12}" >&2 ;;
          *) record_error "could not compare ${fix_commit:0:12} with ${port_rev:0:12} in $repo" ;;
        esac
      fi
      ;;

    *)
      echo "  error: unknown check type '$check' for $id" >&2
      echo "::endgroup::" >&2
      exit 1
      ;;
  esac

  if [[ "$resolved" == true ]]; then
    echo "  RESOLVED: $evidence" >&2
    results="$(jq \
      --argjson entry "$entry" \
      --arg evidence "$evidence" \
      '. + [$entry + {evidence: $evidence}]' <<<"$results")"
  fi

  echo "::endgroup::" >&2
done <<<"$entries"

echo "$results"

if [[ "$errors" -gt 0 ]]; then
  echo "error: $errors check(s) failed; the resolved list above is incomplete" >&2
  exit 2
fi
