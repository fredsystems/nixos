---
name: parallel-work-isolation
description: Use whenever planning or executing work that runs more than one implementation agent at the same time in any of fred's repos -- deciding whether tasks can be parallelised, setting up git worktrees, choosing a branch topology, or merging parallel workstreams back. Codifies the file-conflict vs logic-conflict distinction, the foundation-first pattern for shared types, the one-active-editor-per-region rule, per-worktree build directories, and the integration-branch merge model. Load this before spawning concurrent IMPLEMENTATION sub-agents.
---

# Parallel work isolation

Running several implementation agents at once is only safe when both
halves are handled:

1. **Mechanical isolation** -- they must not corrupt each other's
   files or build artifacts.
2. **Semantic isolation** -- they must not independently change the
   same behaviour.

Most parallel-agent failures come from solving (1) and assuming it
covered (2). It does not.

## The distinction that matters most

> Worktrees stop file conflicts. They do not stop logic conflicts.
> Two agents, two folders, zero merge conflicts, and both quietly
> change how the same function behaves. Git sees no overlap. The tests
> pass in each worktree alone. They break when both land.

Git detects **textual** conflict only. It has no concept of two agents
independently changing what a function _does_. A clean merge whose
combined behaviour is wrong is the characteristic failure of parallel
agent work, and no isolation technology prevents it. Only decomposition
does.

So the first question is never "how do I isolate these agents" but
**"are these tasks actually independent?"**

## Deciding whether tasks can run in parallel

Tasks are parallel-safe only when all hold:

- **Disjoint files.** No two tasks edit the same file.
- **Disjoint behaviour.** No two tasks change the same observable
  behaviour, invariant, or data flow, even through different files.
- **No shared-type edits.** Neither adds a field, variant, or
  signature change to a type the other consumes. This is the most
  commonly missed one -- see foundation-first below.
- **Independent verification.** Each task's tests pass on its own
  branch _and_ would still pass with the other task's changes applied.

If any fails, the tasks are sequential, or need a foundation step
first. "They touch different files" is necessary, not sufficient.

## Foundation-first for shared types

When several tasks each need to add to a shared type -- a common enum,
a config struct, a bottom-of-the-dependency-graph crate -- do **not**
let them race that edit in parallel branches. Instead:

1. Land **one** foundation change on the integration branch that adds
   every shared shell the parallel tasks need: the new variants, the
   new fields, the new config keys, the new signatures.
2. Fork the feature branches from the foundation-carrying integration
   branch.
3. Each feature branch then fills in behaviour behind an interface
   that already exists and that nobody else is editing.

This converts the worst class of conflict (structural edits to a shared
type, which merge badly and break every downstream crate) into no
conflict at all. It costs one extra sequenced step and saves a merge
disaster.

## One active editor per shared region

Where tasks genuinely must touch the same file or region, branches
prevent corruption but do not remove the merge-conflict and
review-serialization tax. Keep **at most one actively-editing agent per
shared-file region at a time**, and rebase the other branches after
each merge.

"Parallel" here means parallel _branches and workstreams_, not several
agents editing the same file at the same instant.

## Mechanical isolation: git worktrees

A worktree gives each agent its own working directory, `HEAD`, and
index against one shared object store.

**Verified isolated per worktree:** working files, `HEAD`, index,
`ORIG_HEAD`, per-worktree refs.

**Verified shared across all worktrees -- these bite:**

| Shared            | Consequence                                                           |
| ----------------- | ----------------------------------------------------------------------- |
| `.git/config`     | A config change in one worktree is immediately visible in all others   |
| `.git/hooks`      | One hook set for every worktree                                        |
| `refs/stash`      | `git stash` is effectively one global variable across all worktrees    |
| Object store      | Safe for concurrent commits, but see `gc` below                        |

Rules that follow:

- **Never `git stash` in an agent worktree.** A stash pushed in one
  tree is visible in every other, and a `stash pop` in the wrong tree
  applies someone else's changes. Commit to a scratch branch instead.
- **Each agent gets its own branch.** Git refuses to check out the same
  branch in two worktrees; this is a feature, not an obstacle.
- **Do not run `git gc --prune=now` while agents are working.** Git's
  own documentation states concurrent `gc` carries a real (if low)
  corruption risk. Let `gc.auto` be, and run manual gc when idle.

### Setup

```sh
git worktree add ../<repo>-<task> -b <task-branch> <integration-branch>
```

A worktree does **not** guarantee a separate build directory. Build
tools default to a tree-relative output path, but an environment
variable or tool configuration overrides that default -- and an
exported `CARGO_TARGET_DIR`, a dev-shell that sets one, or a global
config file applies to every worktree at once, silently collapsing
them onto one output directory.

Before running anything concurrently, verify each build tool's actual
output path per worktree:

```sh
# Rust: must be empty, or a DIFFERENT path per worktree
echo "${CARGO_TARGET_DIR:-<unset: tree-relative, good>}"
```

Check the dev shell too, not just the interactive environment -- a
`mkShell` that exports a build-output variable is invisible until you
enter it.

### Teardown

```sh
git worktree remove ../<repo>-<task>
git worktree prune
```

Remove worktrees when the task merges. Stale worktrees hold branch
locks and confuse the next run.

## Build isolation

**Give every worktree its own build directory.** Do not point several
worktrees at one shared build output.

For Rust specifically: do **not** share `CARGO_TARGET_DIR` across
worktrees. Cargo's lock is per-target-directory and is not aware that
two trees hold different source. Across divergent trees you get either
full serialization (losing the parallelism you set this up for) or
corrupted artifacts. Cargo's own maintainers scope the "safe to share"
claim to a single source tree building different packages -- not to
different worktrees on different branches.

The cost is a full dependency build per worktree. Recover it with a
shared compiler cache (`sccache` via `RUSTC_WRAPPER`), which is the
documented way to share compilation across checkouts without sharing
the build directory. Note that a shared cache helps most with
dependency compilation and least with incremental rebuilds of the crate
under active edit.

Expect occasional brief contention on the global package-cache lock
(`~/.cargo/.package-cache`) even with separate build directories. That
is a real lock working correctly, not a hang -- but it does mean
concurrent dependency-fetching agents will sometimes wait on each
other.

## Containers are usually the wrong tool here

Containers isolate processes and OS state. The parallel-agent problem
is semantic disagreement between agents, which containerization does
not touch. For a single-language project with no external services they
add real cost -- language-server wiring, display plumbing for GUI
tests, copy-on-write penalties on build directories unless you mount
them out -- for isolation that worktrees already provide.

Reach for containers only when you need genuine service isolation (a
per-agent database) or OS-level sandboxing.

**If a repo is Nix-flake-managed, do not introduce a container whose
toolchain is defined separately from the flake.** That reintroduces the
toolchain-drift problem the flake exists to eliminate. Build the image
from the flake so the lock file stays the single source of truth.

## Bring integration into the task, not just the task into integration

Before merging a task branch back, merge the integration branch **into
the task's own worktree first** and resolve there. Doing it in the
other order (integration branch pulls in the task branch directly)
tempts the resolver into picking one side's hunk wholesale; doing it
in the task's worktree instead keeps the task branch as the base, so
each conflicting hunk is resolved by carrying the **integration side's
behaviour forward into the code the task rewrote** -- not by choosing
whichever side's text looks more complete. Report the resolution
**per hunk**, not as a single "merged, resolved conflicts" line: a
hunk-by-hunk account is what lets the orchestrator's review catch a
resolution that silently dropped one side's behaviour.

## Semantic clashes do not need a textual conflict

A renamed field, a changed enum variant's shape, or a newly
feature-gated build can merge with **zero** textual conflicts and
still be broken -- git only diffs text, and two branches can touch
different lines while disagreeing about what a type or a build
configuration means. After every merge, build **every feature
combination** the two branches between them touch, not just the
default build. A clean merge is not evidence the combination compiles,
let alone behaves correctly.

### Compile the merge before pushing it

"No conflict markers, and the linters are happy" is not a verified
merge. The cheapest check that is runs in the worktree after the
merge and **before** the push:

```text
cargo check --workspace --all-targets --all-features --keep-going
```

`--all-targets` is the part that earns its keep. A merge that breaks
only test code still fails every CI job that builds tests, and a
default build never sees it. `--keep-going` reports every broken
crate in one pass rather than one per push.

And the rule no command replaces: **if a fix is already agreed for
after the merge, the merge is not pushable yet.** A branch whose next
commit is already known cannot pass CI, so pushing it buys a red run
that teaches nothing and spends a full matrix to do it. Hold the
push, take the fix, push once.

## A time-critical piece can still run in its own worktree

Parallel isolation is not reserved for independent feature work. A
piece of work that is time-critical for an unrelated reason (a fix
that needs to land before a deadline, a measurement that must happen
now) can run in its own worktree branch alongside the main lane,
_exactly when it satisfies the same independence tests above_ --
disjoint files, disjoint behaviour, no shared-type edits. The
orchestrator merges it back under the same rules as any other
parallel branch; urgency is a reason to isolate it, not a reason to
skip the independence check.

## Branch topology and merging back

For a version or epic executed as several parallel tasks:

```text
main
 └── <version>-integration          the eventual single PR
      ├── task-a/<slug>
      ├── task-b/<slug>
      └── task-c/<slug>
```

- Feature branches fork from the **integration branch**, not `main`.
- The foundation change lands on the integration branch first.
- Each task merges back into the integration branch when green.
- After each merge, the other live branches **rebase** on the
  integration branch to pick up shared changes before continuing. A
  conflict resolved during that rebase follows the same rules as a
  merge conflict above: carry the integration side's behaviour
  forward into the branch's own rewritten code, and report the
  resolution per hunk, not as a single "rebased, resolved conflicts"
  line.
- When all tasks are in, **one PR**: integration branch to `main`.

Merging back is orchestrator work. Do it **sequentially, one branch at
a time**, running the full verification suite after each merge -- not
just the merged branch's tests. The whole point is to catch the
semantic collision that each branch's own tests cannot see. Never
octopus-merge parallel agent branches: that pattern is for trivial
non-conflicting merges, not for reconciling independently written code.

If verification fails only after two branches are combined, that is a
logic conflict. Stop and surface it; do not patch over it in the
integration branch without understanding which task's assumption was
wrong.

## When to stop and ask

- Task decomposition cannot produce semantically disjoint tasks. Say so
  and run sequentially; forced parallelism produces the clean-merge,
  broken-behaviour failure.
- Two parallel branches both need to change the same shared type and a
  foundation step cannot cover it.
- Combined verification fails after a merge that each branch passed
  alone.
- The number of parallel worktrees is growing to keep agents busy
  rather than because the work is genuinely independent.
