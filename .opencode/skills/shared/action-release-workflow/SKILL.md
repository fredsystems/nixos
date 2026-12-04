---
name: action-release-workflow
description: Use when setting up, changing or debugging releases of one of fred's GitHub Actions (fredsystems/flake-update-action, flake-dep-info-action, compare-commits-action, or a new one) -- semantic-release config, `release.yml`, the floating `vN` major tag, choosing a PR title that decides the next version, a release run that succeeded but published nothing, or rolling a new release out to the actions and repos that pin it. Codifies the tag-and-GitHub-release-only setup, why it has no release commit, the `repository.url` trap, the Node version split, and how to confirm a release actually happened.
---

# Releasing fred's GitHub Actions

fred's actions release from `main` with semantic-release: every merge is
analysed, and if its commits call for one, a tag and a GitHub release are
created and the floating major tag (`v3`) is moved to it. Callers pin a
full SHA with the exact tag as a comment (`ci-workflow-setup`), so
Renovate rolls each release out as an ordinary PR.

## Configuration

semantic-release config lives in `package.json` (`release` key) or
`.releaserc.json`. A composite action with no Node code still gets a
private `package.json` holding only the release tooling, so Renovate
keeps it current.

```json
{
  "repository": {
    "type": "git",
    "url": "git+https://github.com/fredsystems/<this-repo>.git"
  },
  "release": {
    "branches": ["main"],
    "plugins": [
      "@semantic-release/commit-analyzer",
      "@semantic-release/release-notes-generator",
      [
        "@semantic-release/github",
        { "successComment": false, "failComment": false, "releasedLabels": false }
      ]
    ]
  }
}
```

- **No `@semantic-release/changelog`, `git` or `npm`.** `main` requires a
  status check, so the bot cannot push a release commit, and the actions
  are not published to npm. `CHANGELOG.md` is frozen with a note pointing
  at the Releases page.
- **`repository.url` must name this repository.** semantic-release takes
  the remote from it. flake-dep-info-action's still named the archived
  upstream it was forked from: the release run compared against that
  repo's `main`, logged "The local branch main is behind the remote one,
  therefore a new version won't be published", and exited green. Had it
  gone on, it would have pushed the tag there. Check this field in every
  forked or copied repo.
- **List every plugin as a pinned devDependency** (including
  `@semantic-release/github`), so Renovate bumps them.

## The workflow

`.github/workflows/release.yml`, the same in each action:

```yaml
name: release
on:
  push:
    branches: [main]
concurrency: release
permissions:
  contents: write
jobs:
  release:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@<sha> # vX.Y.Z
        with:
          fetch-depth: 0
      - uses: actions/setup-node@<sha> # vX.Y.Z
        with:
          node-version: 26
          cache: npm
      - run: npm ci
      - name: Release
        env:
          GITHUB_TOKEN: ${{ github.token }}
        run: npx semantic-release
      - name: Move floating major tag
        run: |
          set -euo pipefail
          git fetch --tags --force
          tag="$(git tag --points-at HEAD | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true)"
          if [ -z "${tag}" ]; then
            echo "No release was made on this run; nothing to do."
            exit 0
          fi
          major="${tag%%.*}"
          target="$(git rev-parse "${tag}^{commit}")"
          if current="$(git rev-parse -q --verify "refs/tags/${major}^{commit}")" &&
            ! git merge-base --is-ancestor "${current}" "${target}"; then
            echo "${major} is at ${current}, past ${tag}; leaving it."
            exit 0
          fi
          git tag -f "${major}" "${tag}"
          git push -f origin "refs/tags/${major}"
```

The ancestor check matters. Re-running an old release run checks out
that run's commit: semantic-release publishes nothing, but the commit
still carries its old tag, and without the check `vN` would move back to
it. Every caller on `@vN` would then get the older release.

Node 26 is for semantic-release 26 (it needs Node 26.13 or later). The action's own
runtime (`runs.using: node24`) and its dev shell's `nodejs_24` are
unaffected; see `toolchain-ownership`.

## The PR title is the release

PRs are squash-merged, so the PR title becomes the commit
semantic-release reads:

| Squash commit                                    | Release |
| ------------------------------------------------ | ------- |
| title `fix: ...`, `fix(deps): ...`               | patch   |
| title `feat: ...`                                | minor   |
| any type, with a `BREAKING CHANGE: ...` footer   | major   |
| title `chore:`, `ci:`, `docs:`, `refactor:`, ... | none    |

Choose the title for the release you want, and say in the PR body which
version merging it produces. A dependency bump that changes `dist/` is
`fix(deps)`, so callers get it; a CI-only change is `ci:` and releases
nothing.

**Never use `feat!:`.** The analyzer runs its default (Angular) preset,
whose header pattern does not match a `!`: a `feat!:` commit is not a
breaking change, it is not parsed at all, and releases **nothing**. A
major release needs the footer in the squash commit's body, which the PR
title cannot carry. Pass it at merge time:

```bash
gh pr merge <n> --squash --body 'BREAKING CHANGE: <what callers must change>'
```

A major starts a new `vN` line, and every caller must change its pin, so
only make one deliberately.

## Before merging a release-producing PR

- Bundled runtime is clean: `npm audit --omit=dev` reports 0 (that is
  what `dist/` contains). Fix with `npm audit fix` (no `--force`), then
  rebuild `dist/`. Advisories only in the release tooling do not ship.
- `dist/` is rebuilt and committed; CI's freshness check enforces it.
- For a new or changed release setup, dry-run on `main` (the branch must
  exist on the remote, and a local `main` must equal `origin/main`):

  ```bash
  GITHUB_TOKEN=$(gh auth token) nix shell nixpkgs#nodejs_26 -c \
    npx semantic-release --dry-run --no-ci --branches main
  ```

  It must find the last tag, count the commits since, and print "The
  next release version is X.Y.Z".

## After merge: confirm it released

A green release run is not a release; the no-op above was green too.

```bash
gh release list -R fredsystems/<repo> -L 2
git ls-remote https://github.com/fredsystems/<repo> refs/tags/vX.Y.Z refs/tags/vX
```

The new `vX.Y.Z` must be listed, and `vX` must point at the same commit.
If not, read the run's semantic-release log for why it stopped.

## Rolling out

- **Release dependencies first.** flake-update-action pins
  flake-dep-info-action and compare-commits-action: release those, then
  bump its pins (SHA plus exact tag comment) in a `fix(deps)` PR, then
  release it.
- Renovate then opens the bump PRs in every repo that pins the action.
  Renovate reported "Could not determine new digest" once while new tags
  were being created; a local lookup run (`RENOVATE_PLATFORM=local
  RENOVATE_DRY_RUN=lookup nix run nixpkgs#renovate`) resolved the same
  pins cleanly afterwards. Run that before changing any config over it.
