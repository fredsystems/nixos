---
name: ci-workflow-setup
description: Use when creating or editing GitHub Actions workflows in any of fred's repos -- a new repo's CI, `lint.yaml`, `ci.yml`, `update-flakes.yaml`, `renovate.json` -- when adding a CI step, test or build job, when pinning or bumping a `uses:` action, when choosing which job is the required status check, or when a CI job runs a different tool or toolchain than the dev shell. Codifies the single required check, running hooks and tests through the flake's dev shell, building the package in CI, testing a GitHub Action by running it, SHA pins with exact tag comments, Renovate, the flake-update workflow and its central scheduler, and the fredsystems.cachix substituter.
---

# CI workflow setup

CI in fred's repos runs the same tools the dev shell does, gates merges
on one required check, and builds and runs what the repo ships. The
flake side is `project-flake-setup`; where each tool comes from is
`toolchain-ownership`. For sdr-enthusiasts repos the template
(`sdr-enthusiasts/sdr-e-base-repo-setup`) supplies `lint.yaml`,
`update-flakes.yaml` and `renovate.json`; change them there.

## The required check

- Branch protection requires **one** check per repo (`build-and-check`,
  `CI Success`, `Lint`, ...). Only jobs that check covers gate a merge.
- **A new step goes inside the required job, or the new job goes into
  the aggregate's `needs`.** A job outside both can fail on every PR
  while everything merges.
- Several jobs are aggregated by one job that fails unless each succeeded:

  ```yaml
  ci-success:
    name: CI Success
    needs: [build-and-check, test, nix-build]
    if: always()
    runs-on: ubuntu-latest
    steps:
      - run: |
          for r in ${{ join(needs.*.result, ' ') }}; do
            [ "$r" = success ] || { echo "a job ended with: $r"; exit 1; }
          done
  ```

- Trigger on `pull_request` **and** `merge_group` (merge queues run the
  required check again), and cancel superseded runs:

  ```yaml
  concurrency:
    group: ${{ github.workflow }}-${{ github.ref }}
    cancel-in-progress: true
  ```

  Not `github.head_ref`: that is the source branch name, so two fork PRs
  from same-named branches (`patch-1`) would cancel each other's runs.
  `github.ref` is unique per PR and per merge queue entry.

## What CI runs

- **Hooks, through the dev shell**, so CI and a local commit run the same
  tool versions:

  ```yaml
  - name: Run checks in devShell
    env:
      GITHUB_TOKEN: ${{ github.token }} # lychee's GitHub API fallback
    run: nix develop --impure -c pre-commit run --all-files
  ```

  A repo whose tsc hook uses `tscCommand` must have `node_modules` first:
  the dev shell's `shellHook` runs `npm install`, or CI runs `npm ci`
  before the hooks.
- **Tests**, in the dev shell (`npm test`, `cargo test`, `just ci`, ...).
- **The package build:** `nix build .#<package> --print-build-logs` for
  every package the flake exports. A package nothing builds breaks
  unnoticed (zabbid's and fred-cal's did).
- **Rust CI legs on rustup** set `RUSTUP_TOOLCHAIN`; see
  `toolchain-ownership`.

## Testing a GitHub Action

An action is tested by running it, not only by unit tests:

- **Unit tests** with `node:test` (`node --test src/*.test.ts`). Node runs
  `.ts` directly, so there are no test dependencies. It only strips
  types: modules the tests import must use erasable syntax (no `enum`, no
  `namespace` with code, no constructor parameter properties, no
  `import x = require()`), or they fail with
  `ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX`. Import with the `.ts` extension
  and set `rewriteRelativeImportExtensions` in `tsconfig.json` so tsc's
  output still works. Move the logic out of
  `main.ts` into plain functions that take their inputs (inject a minimal
  client interface instead of Octokit) and leave `main.ts` only the
  `@actions/core` I/O.
- **`dist/` freshness:** rebuild (`npm run build && npm run package`), then
  fail on any change, including new files, with an `::error::` saying how
  to fix it. `git diff --exit-code` alone misses untracked files, so mark
  them intent-to-add first, then diff against `HEAD` (intent-to-add
  stages a deleted file's removal, which a diff against the index would
  miss):

  ```bash
  git add --intent-to-add -- dist/
  if ! git diff --exit-code HEAD -- dist/; then
    echo "::error::dist/ is stale. Run npm run build and npm run package, then commit the result." >&2
    exit 1
  fi
  ```

  The action runs the committed `dist/`, not the source.
- **Run the action itself** with `uses: ./` on real data (the repo's own
  `flake.lock`, its own tag range, a fixture flake under `tests/`), then
  assert its outputs in a following step. For an action whose job is a
  side effect (opening a PR), add an input that skips the side effect
  (`create-pull-request: "false"`) and assert the outputs that describe
  it.
- Pass outputs to assertion scripts through `env:`, never by
  interpolating `${{ }}` into `run:`; the output is arbitrary text.

## Pinning actions

- Every `uses:` is a full 40-character commit SHA plus a comment with the
  exact tag: `actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1`.
  Renovate updates both. A floating comment (`# v7`) or a comment that
  names a different commit than the SHA misleads every reader.
- Take the newest **real release of that action**. `releases/latest` is
  not always it: github/codeql-action's newest release is a
  `codeql-bundle-*` data release, not an action version. List the tags.
- Resolve and check a pin with
  `gh api repos/<owner>/<repo>/commits/<tag> --jq .sha`.
- A repo's own action, in its own workflows, is `uses: ./`.

## Renovate

Start from the template's `renovate.json` (sdr-enthusiasts) or a sibling
fredsystems repo's: `config:recommended` + `config:best-practices`,
`enabledManagers` for what the repo has (`nix`, `github-actions`, `npm`,
`cargo`), `platformAutomerge`, and automerge for action and nix updates.
Renovate does not touch `flake.lock`; `update-flakes.yaml` does.

## Flake updates

- `update-flakes.yaml` runs `fredsystems/flake-update-action` once per
  root input (a matrix over `jq '.nodes.root.inputs | keys' flake.lock`),
  one PR per input, with automerge. Copy it from a sibling repo.
- **It has only `workflow_dispatch`.** github-ci-exporter dispatches it on
  the fleet schedule (`modules/monitoring/master/github-ci-exporter.nix`
  in fredsystems/nixos). A public repo joins the weekly run through the
  `fredsystems/*` / `sdr-enthusiasts/*` jobs with no edit; a **private**
  repo must be added there explicitly. A `schedule:` trigger on top would
  be a second run of the same occurrence.

## Nix in CI

- Installer: `DeterminateSystems/determinate-nix-action` plus
  `magic-nix-cache-action` (`use-flakehub: false`, `use-gha-cache: false`),
  or `cachix/install-nix-action`. Match the repo's siblings.
- **Repos with `check_docker`** (or that use pcc-built tools) substitute
  them from fredsystems.cachix.org instead of compiling them every run:

  ```yaml
  extra_nix_config: |
    extra-substituters = https://fredsystems.cachix.org
    extra-trusted-public-keys = fredsystems.cachix.org-1:XeBBi2vhK7BV9Wez1VIJx2uSYNRsHdjGBQbjssp+/wk=
  ```

- Self-hosted runner labels go in pcc's `extraActionlintRunnerLabels`.

## Verify before pushing

- `nix run nixpkgs#actionlint -- .github/workflows/*.y*ml` is clean (the
  hooks run it too).
- Every pin's comment matches its SHA.
- After the PR's first run, open the run and confirm the new steps
  **ran** and passed. A step skipped by an `if:`, or a job outside the
  required check, is green and proves nothing.
