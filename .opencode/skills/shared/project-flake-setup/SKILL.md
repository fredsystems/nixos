---
name: project-flake-setup
description: Use when creating a new repository in any of fred's orgs (fredsystems, sdr-enthusiasts), when writing or restructuring a project's `flake.nix`, when wiring or bumping `pre-commit-checks` (pcc, the `precommit` / `precommit-base` flake input), when adding a repo-local pre-commit hook, or when tempted to call `git-hooks.lib.<system>.run` directly, add `flake-utils` or a `rust-overlay` input, or exclude binary files from the text hooks. Codifies the standard flake shape -- `mkCheck` for hooks, `devShells.default` built from the check, the package carrying its own build inputs -- and the sdr-enthusiasts template script.
---

# Project flake setup

Every one of fred's repos gets its dev shell and its lint hooks from a
`flake.nix` that consumes `github:FredSystems/pre-commit-checks` (pcc).
pcc owns the hook set and the hook tool; the repo owns its toolchain
(see `toolchain-ownership`) and its own packages. This skill is the
shape of that flake. The authoritative interface is pcc's `README.md`
and `flake.nix`; read them when an argument here is not enough.

## New repositories

- **sdr-enthusiasts repos** (Docker images, guides, small tools): do not
  hand-write the flake. `sdr-enthusiasts/sdr-e-base-repo-setup` holds
  the canonical `flake.nix`, `.envrc`, `lint.yaml` and
  `renovate.json`, and `copy_nix_files.sh` copies them into a new repo
  (`--dry-run` first). Change the template there, not one repo at a
  time: every copy of a bad template has to be fixed by hand later.
- **fredsystems repos**: start from the shape below, then add the
  language bundle(s) and the repo's own packages.

Either way, the repo also needs CI (`ci-workflow-setup`) and, for a
GitHub Action, a release workflow (`action-release-workflow`).

## The shape

```nix
{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    precommit = {
      url = "github:FredSystems/pre-commit-checks";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    { self, nixpkgs, precommit, ... }:
    let
      inherit (nixpkgs) lib;
      systems = precommit.lib.supportedSystems;
    in
    {
      checks = lib.genAttrs systems (system: {
        pre-commit = precommit.lib.mkCheck {
          inherit system;
          src = ./.;
          # language bundles, extraExcludes, extraHooks: see below
        };
      });

      devShells = lib.genAttrs systems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          chk = self.checks.${system}.pre-commit;
        in
        {
          default = pkgs.mkShell {
            packages = chk.enabledPackages ++ [ /* the repo's own tools */ ];
            inherit (chk) shellHook;
          };
        }
      );
    };
}
```

The rules behind it:

- **`nixpkgs.follows`** on the pcc input, so the hooks' tools (biome,
  tombi, nixfmt, ...) are the same store paths as the dev shell's and come
  from cache.nixos.org.
- **Systems come from `precommit.lib.supportedSystems`.** No
  `flake-utils` input: it is one more lock entry and weekly update PR
  for a `genAttrs`.
- **`devShells.<system>.default`**, never the deprecated `devShell`
  output (its use is a `nix flake check` warning).
- **The dev shell takes `enabledPackages` and `shellHook` from the
  check.** The shell hook installs the git hooks and repairs clones a
  hook-tool switch broke; skipping it leaves a clone with no hooks or
  stale ones. Extend `shellHook` with `''${chk.shellHook} ...''`, never
  replace it.
- **Do not add `pkgs.pre-commit` to the shell.** pcc's hook tool is prek,
  with a `pre-commit` command. Python pre-commit on PATH runs a
  different tool from the installed hooks, and the two cannot share a
  hooks directory (each moves the other's hook to `.legacy` and every
  commit then fails).
- **Leave defaults out.** `check_python = false`, `enableXtask = false`,
  an empty `python` block: they are noise and drift when a default
  changes.

## Hooks

- **Language bundles:** `check_rust` (needs `rustToolchain`),
  `check_javascript` (`javascript.enableBiome` / `enableTsc` /
  `tscCommand`), `check_docker`, `check_python`. Which tool each runs, and
  who owns it, is `toolchain-ownership`.
- **Repo-local hooks go in `extraHooks`, and a plain entry must set
  `enable`** -- pcc rejects a plain attribute set that does not, because
  an entry with a bundle hook's name **replaces it whole**, so
  `xtask-check = { excludes = [ ... ]; };` leaves a hook with no command
  and deletes it in silence. Replacement is also how to disable one
  (`check-yaml.enable = false;`), and `enable` may be the condition for
  a conditional hook. **The guard only sees plain attribute sets**: what
  is inside `mkIf` / `mkMerge` on an entry, or comes from `mkRun`, it
  cannot check. To change only *when* a bundle hook runs, merge onto the
  bundle's own hook, repeating every argument that bundle needs:
  `(precommit.lib.mkRustCheck { inherit system rustToolchain;
  enableXtask = true; xtaskType = "pc"; }).hooks.xtask-check //
  { excludes = [ ... ]; }`. Note `//` **replaces** a list rather than
  extending it, so merging `excludes` onto a hook drops the ones it came
  with.
- **A deleted file never triggers a hook at all**, so a commit deleting
  a source file while otherwise touching only excluded paths runs
  nothing, and a commit that *only* deletes files skips the hook whether
  it excludes anything or not. Before adding an exclusion, name the CI
  job that still runs the same tool over the whole project and check
  that it really does: a `pre-commit run --all-files` step carrying
  `SKIP=<that hook>` does not, and a job behind a path filter does only
  if the filter sees deletions. pcc's README section "Changing a bundle
  hook" records what the guard cannot see.
- **Never call `git-hooks.lib.<system>.run` directly**, and never rebuild
  the hook set from `mkBaseCheck` + friends by hand. git-hooks picks its
  own hook tool, which changed on a flake bump and broke every commit in
  the repos that did this (pcc#110). Six repos also rebuilt the set only
  to add an identical tombi hook, and their copies drifted. If
  `mkCheck` truly cannot express something, use `precommit.lib.mkRun`
  (git-hooks' `run` with the tool pinned), and say why in a comment.
- **Excludes are for text whose exact bytes matter**: fuzz seeds,
  generated JSON, vendored files, `dist/`, a generated `CHANGELOG.md`.
  Narrowing a hook with its own `excludes` is a different thing and
  needs a different test: exclude a path only if nothing that hook runs
  reads it -- a test may well read a Markdown file.
  The whitespace and line-ending fixers already skip binary files, so
  `.woff2` / `.ttf` / `.bin` excludes are dead weight.
- **Self-hosted runner labels** go in `extraActionlintRunnerLabels`;
  actionlint does not read a repo-local `.github/actionlint.yaml`.
- **Link check:** lychee runs on Markdown. Exclude URLs in a root
  `.lycheeignore` (one regex per line). `enableLinkCheck = false` is for
  repos where it truly cannot work, not for one bad link.

## Packages

- **A package declares everything it links.** Its `buildInputs` /
  `nativeBuildInputs` are its own; never rely on the dev shell, or on a
  hook bundle, having put a library on a path. zabbid's `nix build`
  failed unnoticed because only its dev shell had `mariadb-connector-c`.
- **CI builds the package** (`ci-workflow-setup`); a package nothing
  builds is broken by the time someone needs it.

## Bumping pcc

A pcc bump PR can carry breaking interface changes (`feat!:` in pcc's
history). Before merging one:

1. Read pcc's commits since the old lock revision.
2. Apply any migration to this repo in the same PR: renamed hooks
   (`SKIP=` names too), removed arguments, new required ones.
3. Run CI's command: `nix develop --impure -c pre-commit run --all-files`,
   and fix new findings in the bump PR (new linters such as tombi land
   with findings).
4. `nix flake check --no-build` must be clean, with no evaluation
   warnings.

## Verify before pushing

- `nix flake check --no-build`: no errors, no warnings.
- `nix develop --impure -c pre-commit run --all-files` passes, and
  `pre-commit --version` reports prek.
- `nix flake metadata` shows only the inputs you meant to have (no
  leftover `flake-utils` / `rust-overlay`).
- If the repo has a package: `nix build .#default` builds.

Entering the shell after changing it is the user's step; see
`flake-dev-shell-discipline`.
