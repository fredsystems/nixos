---
name: toolchain-ownership
description: 'Use in any of fred''s repos when choosing where a compiler, linter, formatter, runtime or system library comes from -- adding or changing `rust-toolchain.toml`, a Rust toolchain in `flake.nix`, `rustToolchain` for pre-commit-checks, biome, tsc / TypeScript, a Node.js version, `@types/node`, or a library a package links -- and when a pre-commit hook and a project script disagree, two versions of one tool are on PATH, or a dev shell prepends PATH to win. Codifies one owner per tool: who owns each one, and how the hooks, the dev shell, CI and the package build all use that single copy.'
---

# Toolchain ownership: one owner per tool

Every tool in a repo has exactly one owner, and everything that runs the
tool -- the pre-commit hook, the project's own scripts, the dev shell,
CI and the package build -- runs that one copy. Two copies of one tool
always drift, and then the hook passes while `npm run lint` fails, or
PATH order silently decides which compiler you tested with.

Signs a tool has two owners:

- a hook and a project script disagree about the same file;
- `type -a <tool>` lists more than one, with different versions;
- the dev shell prepends something to PATH "so ours wins";
- a comment says "use npm's copy until nixpkgs catches up".

## Who owns what

| Tool                       | Owner                                           | Everything else                                              |
| -------------------------- | ----------------------------------------------- | ------------------------------------------------------------ |
| Rust toolchain             | the repo's `rust-toolchain.toml`                | built from it via `precommit.overlays.rust`; passed to pcc   |
| biome                      | nixpkgs (through the pcc hook set)              | npm scripts call `biome` on PATH; no `@biomejs/biome` in npm |
| tsc / TypeScript           | the project's npm dependencies                  | the hook runs it via `tscCommand`; no nixpkgs `typescript`   |
| Node.js                    | nixpkgs `nodejs_NN` in the dev shell            | one version, matching the runtime the code ships to          |
| Libraries a package links  | the package's own `buildInputs`                 | the dev shell may add them too, but never instead            |
| Hook tool (prek), hook set | pre-commit-checks                               | never `pkgs.pre-commit` in a shell                           |
| pcc-built tools (hadolint) | pre-commit-checks, cached on fredsystems.cachix | use `precommit.packages.<system>.hadolint` outside the hooks |

To change a version, change the owner. Nothing else should need editing.

## Rust

- **The file is `rust-toolchain.toml`.** rustup ignores any other name
  (`rust_toolchain.toml` was in use in two repos and did nothing). It
  lists `clippy` and `rustfmt` (the hooks need them), plus
  `rust-analyzer` and `rust-src` for editors.
- **One toolchain, built once:**

  ```nix
  pkgs = import nixpkgs {
    inherit system;
    overlays = [ precommit.overlays.rust ];
  };
  rustToolchain = pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml;
  ```

  Use it for `pkgs.makeRustPlatform { cargo = rustToolchain; rustc =
  rustToolchain; }`, for the dev shell's `packages`, and as `mkCheck`'s
  `rustToolchain`. pcc adds no Rust of its own to PATH.
- **No `rust-overlay` input of the repo's own.** `precommit.overlays.rust`
  is rust-overlay at pcc's pin, shared by the fleet and bumped with pcc.
- **Extra targets** (a cross-check, say) are a second toolchain derived
  from the same file, kept off the default PATH:

  ```nix
  pkgs.rust-bin.fromRustupToolchain (
    (lib.importTOML ./rust-toolchain.toml).toolchain // { targets = [ "x86_64-pc-windows-gnu" ]; }
  )
  ```

- **rustup-based CI jobs:** `dtolnay/rust-toolchain` only runs `rustup
  default`, and a root `rust-toolchain.toml` overrides that. A matrix leg
  named "1.90.0" was quietly running stable. Set
  `RUSTUP_TOOLCHAIN: ${{ matrix.toolchain }}` on the job, which outranks
  the file.
- **An MSRV leg checks what `rust-version` promises:** `cargo check
  --workspace --all-targets --locked`. Clippy on an old toolchain fails on
  lints that have changed since and on lint names it does not know yet; run
  clippy on the repo's toolchain only.

## JavaScript and TypeScript

- **biome:** remove `@biomejs/biome` from every `package.json`. Scripts
  and `just` recipes call `biome` from PATH, the same binary the hook runs.
  Keep `biome.json`'s `$schema` on the nixpkgs version; a mismatch only
  prints a notice, but it is a sign of a second owner.
- **tsc:** it type-checks against `node_modules` and usually builds the
  project, so npm owns it. Point the hook at it:

  ```nix
  javascript = {
    # Give all four: this set replaces mkCheck's default rather than
    # merging with it, and pcc reads every key.
    enableBiome = true;
    enableTsc = true;
    tsConfig = "tsconfig.json";
    tscCommand = "node_modules/.bin/tsc"; # relative to the repo root
  };
  ```

  In a workspace, point at the tsc npm actually installed for the
  workspace that declares TypeScript; check with `npm ls typescript`.
  Normally that is the root `node_modules/.bin/tsc`. npm nests a copy
  under the workspace (`acarshub-backend/node_modules/.bin/tsc`) only
  when the root slot is taken by another version, as in docker-acarshub,
  where madge's hoisted TypeScript 5 holds the root. The hook runs
  `<tscCommand> --build <tsConfig>` from the repo root, so `tsConfig` must
  name a config that exists there: the root solution config if there is
  one, otherwise the workspace's (`acarshub-backend/tsconfig.json`). The
  hook then needs `node_modules`, so the dev shell (or CI) runs
  `npm ci` / `npm install` before the hooks; pcc skips it in the Nix
  sandbox. Drop nixpkgs `typescript` from the dev shell.
- **Node:** one `nodejs_NN` in the dev shell, the same major as the
  runtime the code ships to (a GitHub Action's `runs.using: node24` means
  `nodejs_24`), and `@types/node` on that major too, not the newest. Tools
  that need a newer Node only to run (semantic-release 26 needs
  Node 26.13 or later) get it in their own CI job via `actions/setup-node`.
  This does not change the runtime.

## System libraries

A library a package links goes in that package's `buildInputs` (and the
`pkg-config` it needs in `nativeBuildInputs`). The dev shell may list it
as well, for `cargo build` outside Nix, but must not be the only place.
zabbid's `nix build` failed, unnoticed because CI never built it, since
only its dev shell had `mariadb-connector-c`. Set `LD_LIBRARY_PATH` for runtime-loaded libraries
in the repo's own shell or wrapper, never through the hook set.

## Diagnosing

```bash
type -a cargo rustc clippy-driver biome tsc node   # more than one hit = two owners
cargo --version; rustc --version                   # must match rust-toolchain.toml
biome --version                                    # must match the hook's biome
```

`nix flake metadata` shows the inputs; a leftover `rust-overlay` or
`flake-utils` input is a second owner of something.

Adding a tool to the dev shell needs the user to re-enter the shell; see
`flake-dev-shell-discipline`.
