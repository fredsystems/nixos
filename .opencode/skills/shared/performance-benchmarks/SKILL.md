---
name: performance-benchmarks
description: Use when changing code in a performance-sensitive area of any of fred's projects — rendering pipelines, parsers, I/O hot paths, data-flatten loops, or anything the project's own skills flag as benchmark-mandated. Codifies the before/after capture procedure, a project-set regression threshold (15% default), the quiet-machine and interleaved-pass confirmation procedure, the recording format, and the "add a benchmark first if none exists" rule. Project-specific skills (e.g. `freminal-bench-table`) list which benchmark file covers which area; this skill is the generic policy that uses those tables.
---

# Performance benchmarks: before/after is mandatory

If a change touches code in a benchmark-mandated area (consult the
project's own catalog skill, e.g. `freminal-bench-table`), the agent
MUST capture benchmark numbers **before and after** the change and
include them in the completion report. No exceptions.

If no appropriate benchmark exists for the code being changed, the
agent MUST create a new benchmark as part of the task **before**
proceeding with the change. Performance regressions must be
justified and documented, or the change must be revised.

This gate applies to **every** subtask that touches a crate or module
sitting on a benchmarked hot path, not just the one that looks like
the performance work. A subtask that "only" adds a module, a
dependency, or a feature flag still moves code the compiler decides
how to inline and lay out — it is not exempt because the diff doesn't
look like a hot-path edit. Gate it before the next subtask starts.

## Procedure

1. Identify the relevant benchmark file(s) and benchmark name(s)
   from the project's catalog skill for the code area you're
   changing. If the project has no catalog and the area looks
   performance-sensitive, stop and ask — don't assume "there are
   no benchmarks for this".
2. **Before** making the change, capture baseline. For Criterion
   (Rust):

   ```sh
   cargo bench --bench <bench-name> -- --save-baseline before
   ```

   For other runners, use the equivalent baseline-save flag.

3. Make the change.
4. **After** the change, capture and compare:

   ```sh
   cargo bench --bench <bench-name> -- --baseline before
   ```

   The runner will print delta percentages.

5. Record results in the completion report (see format below).

This is the minimum shape. For anything beyond a quick sanity check
— and for any result you intend to report as a real regression or a
real win — build both sides in advance and run the quiet-machine,
interleaved, two-pass confirmation procedure below instead of a
single before/after pair.

## Recording format

The completion report MUST include a table like:

```text
| Benchmark | Before | After | Change |
| --- | --- | --- | --- |
| bench_handle_incoming_data | 1.23 ms | 1.19 ms | -3.3% |
```

One row per benchmark touched. Use the names the bench runner
prints, not made-up shorthand.

## Regression threshold

- The threshold is **project-set**: consult the project's own
  benchmark-catalog skill or `agents.md` for the number it names
  (one project's gate is 5%, not the default below — check before
  assuming). Use **15%** only when the project names none.
- A regression at or under the threshold is acceptable if the
  change provides correctness or maintainability benefits that
  outweigh the performance cost. Still call it out explicitly.
- A regression **confirmed** over the threshold (see Confirmation
  below) is a **stop**: report it and let the maintainer decide,
  rather than justifying it yourself and shipping.
- Wins of any size are reported as such — no need to justify a
  speedup.

## Confirmation: two passes, interleaved

A single before/after run proves nothing on a machine doing anything
else at the time. Before trusting a delta enough to call it a
regression or a win:

- **Build both binaries in advance.** Nothing should compile during
  the capture window — a compile competing for CPU during either run
  is itself a confound.
- **Run base and head interleaved**: base, head, base, head — not
  base run to completion, then head run to completion. Interleaving
  spreads any drift (thermal, background load) evenly across both
  sides instead of handing it all to whichever side runs second.
- **A regression counts only once it reproduces on two of the
  interleaved passes.** One high reading is noise until a second pass
  confirms it.

## Quiet machine

Before every capture, poll until the machine is actually idle — don't
trust load average, which I/O and background indexers (and this
agent's own other lanes) inflate independently of CPU work:

- Linux PSI: `/proc/pressure/cpu`'s "some avg10" below **2.00**.
- `vmstat`: idle column at or above **90%**.
- macOS has neither: use `top -l 2 -n 0 -s 1`'s second "CPU usage"
  line, idle at or above **90%**.

```sh
awk '/^some/ {sub("avg10=","",$2); print $2}' /proc/pressure/cpu
vmstat 1 3
```

Poll until both hold, bounded by a project-chosen ceiling (default:
30 minutes). If the ceiling expires with the machine still not
quiet, stop: report that the measurement is blocked on machine
contention and ask the maintainer, rather than widening the
threshold or capturing anyway. A capture taken while the machine
isn't quiet is not a measurement — never record its numbers.

Also pause any other
agent lanes that would compete for the CPU during the capture slot —
a sibling lane building or testing is exactly the contention this
check exists to catch.

## Base side: build it in its own tree

Build the baseline from a **detached worktree** or a `git archive`
export of the base commit — never by checking the working tree back
to base and forward again, which churns mtimes and risks a dirty-tree
mistake.

Give the baseline build its **own build/target directory, always**.
A `git archive` export's files carry the **commit's** mtime, not the
extraction time — if the baseline and the head share one build/target
directory, the build tool can conclude the baseline's objects are
already up to date and silently reuse (or partially reuse) the head's
build, producing a baseline number for code that was never actually
built. (See `parallel-work-isolation` for the same per-worktree build
directory rule in general.)

If running the identical measurement on both sides requires a
benchmark-only edit (a harness fix, a new save-baseline flag, a
changed sample count), make that edit **identically on both sides**.
A line that merely follows an API change the task itself made is
**not** identical across sides — each side keeps its own version of
that line, matching its own code.

Criterion writes saved baselines (the `--save-baseline before` data
`--baseline before` later compares against) into a `criterion`
directory under the build's target directory. Separate per-side
target directories therefore split the baseline from the comparison
run too — the `before` baseline saved in the base tree's target
directory is invisible to a `cargo bench` invoked from the head tree.
Point both sides at one shared `CRITERION_HOME` (or copy the saved
baseline's measurement data across after the base capture) while
leaving the rest of each side's build artifacts in its own target
directory:

```sh
export CRITERION_HOME="$(mktemp -d)"   # one per comparison
(cd base-tree && cargo bench --bench <bench-name> -- --save-baseline before)
(cd head-tree && cargo bench --bench <bench-name> -- --baseline before)
```

Use a fresh directory for each comparison, shared only by its base and
head runs: another lane saving the same baseline name into a shared
directory silently replaces yours. Both commands must agree on
`CRITERION_HOME` — that is what makes the
before/after pair in the Procedure section above and the per-worktree
build directories in this section consistent with each other.

## "Noise" is a claim, not an excuse

Don't write off a swing as noise without evidence. Evidence is:

- Two passes disagreeing with each other, not just with expectation.
- Alternated direct runs (outside the bench harness) that overlap.

"No changed code runs on that path" is **not** evidence — code layout
(inlining decisions, loop alignment, instruction-cache placement)
shifts measurably even for unrelated hot loops when something
elsewhere in the binary changes. Treat an unexplained swing as real
until one of the two checks above clears it.

## Escalation when a regression won't go away

1. Trim the change to the smallest version that still does the job.
2. Re-measure (quiet machine, interleaved, two confirming passes).
3. Report the result — trimmed or not, resolved or not.

Any residual regression past that point is the maintainer's call, not
the agent's to adjudicate alone.

## Profiling method

A confirmed regression (or an unexplained win) needs a cause before it
goes to the maintainer, not just a number:

- User-space `perf` works under the common hardened default
  `perf_event_paranoid=2` using the `:u` (userspace-only) event suffix
  — `cycles:u`, `instructions:u` — without elevated privileges.
- Get a usable call graph with a frame-pointer build
  (`-C force-frame-pointers=yes` or the project's equivalent) or
  `perf record --call-graph dwarf`; neither needs root.
- Compare **instruction counts** alongside wall time, normalised
  against the work both sides do identically — but a measured
  slowdown is a real cost even when the slower variant executes
  fewer instructions. Code-layout effects (inlining, cache placement,
  branch prediction) are a cause of a regression, not a reason to
  dismiss it. Instruction counts and other hardware counters (cache
  misses, branch misses) exist to help find that cause; never use
  them to wave away the timing itself.
- When the numbers don't add up, read the disassembly. Hoisting,
  inlining, and loop-unrolling differences explain most "impossible"
  deltas.
- If a benchmark measures something other than its name claims (e.g.
  an "insert" benchmark whose iteration also includes teardown),
  **split it** into what it actually measures — don't accept the
  conflated number and don't hide it either.
- The benchmark harness itself can change results — a
  baseline-comparison mode that alters process state (forking a
  comparison process, changing allocator behaviour) is a confound.
  Cross-check with direct runs outside the harness before trusting a
  harness-reported delta.

## When no benchmark exists

If you're changing code in a benchmark-mandated area but no
benchmark covers the specific code path, **add a benchmark first**,
in the same PR, **before** the change. The added benchmark itself
should land in a separate commit ahead of the behavioral change so
the baseline is a clean "before" measurement.

Place new benchmarks in the crate/package that owns the code being
measured, following the existing pattern in that project.

## When to stop and ask

- The change is in a benchmark-mandated area but no obvious
  benchmark fits. Stop — describe what you'd need to benchmark and
  ask if a new benchmark is in scope.
- Numbers swing wildly between runs and the evidence bar above
  isn't met. Rebench on a quiet machine using the interleaved
  two-pass procedure before concluding either way.
- A regression confirms over the project's threshold. That is a
  stop by definition above — surface it with the profiling findings
  rather than deciding to ship it.
