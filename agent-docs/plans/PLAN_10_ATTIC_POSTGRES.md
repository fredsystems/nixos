# Plan 10: Attic on PostgreSQL

- **Status:** complete (cut over 2026-12-02; merged 2026-12-02, #3100),
  ahead of Plans 02, 06, 07 and 08 by the owner's decision; see "Execution
  model".
- **Depends on:** nothing.
- **Branch:** `plan10/attic-postgres-impl`, one PR for 10.1-10.7.

## Goal

Move atticd's database on fredhub from SQLite to PostgreSQL, keeping the
cache's contents and its signing key, so that concurrent pushes stop
failing.

## Background

On 2026-12-02 the nixpkgs-stable bump (#3094) rebuilt all nine servers,
and their CI jobs pushed to attic at the same time. Every one failed:
from 09:56 to 10:05 atticd logged `Database error: Failed to acquire
connection from pool: Connection pool timed out` 55 times and answered
each push with a 500. Nothing failed outside that window, atticd did not
restart, and the disk was 35% full. The owner has hit the same errors
before.

SQLite allows one writer at a time. atticd opens the database through
sea-orm's default sqlx pool (10 connections, 30 s acquire timeout;
`server/src/lib.rs` passes only the URL), so concurrent writers queue on
the write lock until they time out, 30 s apart in the log. atticd's
`[database]` settings are only `url` and `heartbeat`, so the pool cannot
be tuned. PostgreSQL takes concurrent writers.

The database also bounds garbage collection. Orphan chunk reaping is
capped per pass by backend (`server/src/gc.rs`): 500 on SQLite, 65,535
on PostgreSQL. That cap is why `modules/services/attic/attic_server.nix`
runs a pass every 15 minutes instead of upstream's 12 hours.

State on 2026-12-02, attic `0-unstable-2026-07-06`:

| Table            | Rows      |
| ---------------- | --------- |
| cache            | 1         |
| nar              | 42,756    |
| object           | 52,826    |
| chunk            | 3,163,871 |
| chunkref         | 6,723,970 |
| seaql_migrations | 15        |

`server.db` is 4.5 GB, in `/var/lib/private/atticd` (atticd runs with
`DynamicUser`). The chunks are 101 GB of local storage under
`/var/lib/atticd/storage`, which the move does not touch: rows name
their files, and the files stay where they are. fredhub has 32 cores,
125 GB of RAM and no PostgreSQL yet.

Later on 2026-12-02, with atticd's statements logged (`RUST_LOG=
sqlx::query=info`), the cause of that day's failures turned out to be
narrower than SQLite itself, and was fixed by hand on the live database:

- **No planner statistics.** The NixOS 26.11 upgrade that morning moved
  attic from `0-unstable-2025-09-24` to `0-unstable-2026-07-06`, whose
  migration `m20260508_000001_add_chunk_state_holders_index` adds
  `chunk(state, holders_count)`. `ANALYZE` had never run, so SQLite
  chose that index for every chunk lookup during an upload
  (`chunk_hash = ? AND state = ? AND compression = ?`) and scanned the
  3.1M valid chunks: 0.6 s per lookup on atticd's single connection.
  `ANALYZE` put the lookups back on `idx-chunk-chunk-hash` (60 us).
- **No index on `object.nar_id`.** Garbage collection's orphan-NAR
  delete is one unbatched statement, and the foreign key from `object`
  has no index, so each pass compared every NAR with every object
  (42,700 x 52,800) and held the write lock for about 5.5 minutes.
  `local_idx_object_nar_id` fixed it.

Neither fix is in Nix, so a recreated database loses both. PostgreSQL
keeps statistics itself (autovacuum), takes concurrent writers, and gives
atticd a 10-connection pool where sea-orm forces SQLite to one; the two
indexes are declared here anyway (10.4).

## Decisions

- **Migrate the data; do not start fresh.** The cache's NAR signing
  keypair lives in its `cache` row. A fresh database means a new cache,
  a new key, and Procedure C in `agent-docs/ATTIC_OPERATIONS.md`: a new
  `trusted-public-keys` entry in `modules/base/system.nix`, maranello
  deployed first, and a cold cache refilled from cache.nixos.org and CI.
  Copying the rows keeps the key, the tokens (which atticd validates
  against `atticd_env`, not the database) and the warm cache.
- **atticd creates the schema; the copy moves data only.** The SQLite
  schema uses types PostgreSQL does not have
  (`timestamp_with_timezone_text`, `char(1)` state codes, integers as
  booleans), so a schema translated by a tool would differ from the one
  atticd's own migrations expect. `atticd --mode db-migrations` creates
  the real PostgreSQL schema; each table is then exported from SQLite as
  CSV and loaded with `COPY` into it, so PostgreSQL checks every value
  against atticd's column types, and every `id` sequence is reset to the
  copied maximum. (pgloader was the stub's choice; CSV and `COPY` has no
  cast rules to tune and every step is visible.)
- **Rehearse before cutting over.** The copy runs first against a
  snapshot of `server.db` into a scratch database, with atticd still
  serving from SQLite, and is checked (row counts per table, the cache's
  public key, a narinfo served from the copy) before the real run.
- **SQLite stays for rollback.** `server.db` is left untouched after the
  cut-over until the owner removes it. Rolling back is setting
  `database.url` back.
- **PostgreSQL on fredhub, over its Unix socket, with peer
  authentication** as the `atticd` user, so there is no password to put
  in sops.

## Decisions at activation

By the owner, 2026-12-02:

- **Merge order:** ahead of Plans 02, 06, 07 and 08; see "Execution
  model".
- **Copy:** CSV and `COPY`, not pgloader; see "Decisions".
- **PostgreSQL 18**, pinned (`pkgs.postgresql_18`): a major upgrade
  later needs a dump and restore, so the version is never implicit.
- **Indexes:** `object(nar_id)` and `nar(nar_hash)` are declared in Nix
  (10.4), though PostgreSQL does not need them to fix the failure: its
  orphan search is a hash anti-join, a NAR lookup scans 42,700 rows in a
  few milliseconds, and neither blocks other writers. They are cheap
  insurance for cascaded deletes after a large expiry and for every
  upload's NAR lookup.
- **Cut-over:** the owner picks the moment once 10.1-10.4 are done
  (10.5 stops and asks).
- **Keeping SQLite:** decided after the cut-over. Deleting `server.db`
  and the snapshots is irreversible, so it is the owner's call, not a
  subtask.
- **GC interval:** 1 hour, signed off with this breakdown. PostgreSQL
  reaps up to 65,535 orphan chunks per pass, so 24 passes a day reap
  about 1.5M against roughly 16,000 produced, in small passes.

## Execution model

Strictly in order, one commit each on `plan10/attic-postgres-impl`, one
PR. 10.1 is deployed to fredhub from the branch before 10.3 (the
rehearsal needs a running PostgreSQL); 10.4 is committed but deployed
only at 10.5. Every deploy to fredhub needs the owner's go-ahead: atticd
is the fleet's cache.

10.3 is a gate. If the copy cannot be made to verify (row counts, the
signing key, a narinfo and NAR served from the copy), stop and revise
"Decisions" with the owner before 10.4.

**Completes ahead of Plans 02, 06, 07 and 08, as a documented
exception** to `plan-sequencing-discipline`'s contiguous-prefix rule, as
Plans 03-05 and 09 did. Plans 02, 06 and 08 are in progress and 07 is a
stub on hold, so none can be renumbered; the owner decided (2026-12-02)
that this plan completes regardless, because nothing in it depends on
those plans or the other way round.

## Subtasks

### 10.1 -- PostgreSQL on fredhub

Scope: `modules/services/attic/attic_server.nix`.

What: `services.postgresql` with `enable = true`, `package =
pkgs.postgresql_18`, `ensureDatabases = [ "atticd" ]` and `ensureUsers =
[ { name = "atticd"; ensureDBOwnership = true; } ]`; and
`deployment.criticalUnits."postgresql.service"`, with a description in
the style of atticd's. atticd itself is unchanged and stays on SQLite.

Verification: `scripts/impacted-hosts.sh --os linux --eval` (fredhub);
then, with the owner's go-ahead, deploy fredhub and check
`systemctl is-active postgresql` and that `atticd` owns the database
(`\l atticd`).

### 10.2 -- The copy script

Scope: `scripts/attic-sqlite-to-postgres.sh` (new).

What: `attic-sqlite-to-postgres.sh SQLITE_DB PG_DATABASE`, run as root on
fredhub. It takes `atticd` from the running unit's `ExecStart` (so the
migrations match the deployed version), `psql` from the system and
`sqlite3` from `PATH`. In order:

1. Refuse if any attic table in `PG_DATABASE` has rows.
2. Snapshot `SQLITE_DB` with `.backup` into a temporary directory.
3. Run `atticd --mode db-migrations` against `PG_DATABASE` as the
   `postgres` role, then hand every table and sequence in `public` to
   `atticd` (`ALTER ... OWNER TO atticd`).
4. Export `cache`, `nar`, `object`, `chunk` and `chunkref` from the
   snapshot as CSV, with column lists read from the PostgreSQL schema, so
   a NULL and an empty string stay distinct.
5. Load them in that order (parents first) with `\copy`, in one
   transaction.
6. `setval` each table's `id` sequence to its maximum, then `ANALYZE`.
7. Verify: equal row counts per table, an equal `cache.keypair`, and print
   the time each step took.

It never writes to `SQLITE_DB` and never starts or stops a service.

Verification: shellcheck and the `#!/usr/bin/env bash` shebang
(pre-commit); behaviour is verified by 10.3.

### 10.3 -- Rehearsal

Scope: operational, on fredhub; no tracked files except this plan (the
recorded timings).

What: create a scratch database `atticd_rehearsal` owned by `atticd`, run
10.2 against the live `server.db` into it, and verify. Then start a
throwaway `atticd --mode api-server` on `127.0.0.1:8081` against the
rehearsal database and the same storage, and compare a narinfo and a NAR
(by hash) for the same store path with the live server on `:8080`. Prove
peer authentication works from inside atticd's sandbox
(`DynamicUser`, `PrivateUsers`) by running the throwaway server as a
transient unit with the same properties. Stop the server, drop
`atticd_rehearsal`, and record the timings here; the copy's duration
sets the cut-over window.

Verification: as listed; a failure is a stop (the gate above).

Done 2026-12-02, passed:

- **The copy took 96 s** from the live `server.db` (2 s snapshot, 7 s
  export, 85 s load, 1 s `ANALYZE`): cache 1, nar 42,838, chunk
  3,172,486, object 53,112, chunkref 6,751,204 rows, all equal, and the
  keypair identical. Digests of `object` and `chunk` matched, NULL and
  empty strings survived the CSV, booleans and timestamps converted
  (timestamps to PostgreSQL's microseconds), the 15 migration rows
  matched, `atticd` owned all six tables, and the sequences continued past
  the copied maximum.
- **Served from the copy** on `:8081`, as `atticd` in a transient unit
  with `DynamicUser`, `PrivateUsers` and `ProtectSystem=strict`: the
  narinfo of a maranello system closure was byte-identical to the live
  server's, signature included, and its NAR had the same SHA-256.
- **One finding: the URL must name the role.** Without `user=` in the
  URL, sqlx sends the name the process sees for itself, which inside
  `PrivateUsers` is `anonymous`; PostgreSQL identified the peer as
  `atticd` and refused the mismatch. `&user=atticd` fixes it, still with
  peer authentication; 10.4's URL carries it.

Uploads and GC were not exercised against the copy: a second server would
write chunks into the live storage. They use the same connection and
authentication.

### 10.4 -- atticd on PostgreSQL

Scope: `modules/services/attic/attic_server.nix`.

What: `settings.database.url =
"postgresql:///atticd?host=/run/postgresql&user=atticd"` (the role must be
named; see 10.3. The module then orders atticd after
`postgresql.target`); atticd's
`ExecStartPre` runs `atticd --mode db-migrations` and then `psql`
creating `local_idx_object_nar_id ON object (nar_id)` and
`local_idx_nar_nar_hash ON nar (nar_hash)` with `IF NOT EXISTS`; the GC
interval becomes `1 hour`, with its comment rewritten for PostgreSQL's
65,535-chunk cap. Committed, not deployed.

Verification: `scripts/impacted-hosts.sh --os linux --eval`; the
generated unit shows the `ExecStartPre` lines and `After=postgresql.target`.

### 10.5 -- Cut-over

Scope: operational, on fredhub. **Stops and asks the owner for the
moment first.**

What: with CI quiet, stop atticd; run 10.2 from `server.db` into the
empty `atticd` database; deploy 10.4 to fredhub; start atticd. Verify as
in "Verifying a change" in `agent-docs/ATTIC_OPERATIONS.md` (anonymous
`nix-cache-info`, a push from a desktop), plus a narinfo for a store path
pushed before the cut-over, no pool or lock errors in the journal, and a
green CI run that pushes. Rollback: revert 10.4's `database.url`, deploy,
restart; `server.db` is untouched.

Done 2026-12-02, 15:43-15:46. CI was idle; atticd was stopped at 15:43:50,
the copy verified in 96 s (the same counts as the rehearsal, keypair
identical), and the deploy had atticd serving from PostgreSQL at 15:45:50:
about 2 minutes down. Its `ExecStartPre` created both indexes. Verified: an
anonymous `nix-cache-info`; the pre-move maranello narinfo and NAR as in the
rehearsal; a new path pushed from a desktop, landing in PostgreSQL (53,112 to
53,113 objects) and served back signed; `nix store verify` accepting both with
the fleet's key; no errors in atticd's journal; three pooled connections as
`atticd`. The green CI run is this plan's PR, which pushes fredhub.

### 10.6 -- Runbook

Scope: `agent-docs/ATTIC_OPERATIONS.md`.

What: where the database lives and how atticd reaches it; Procedure C
with PostgreSQL (`ensureDatabases` gives an empty database, atticd's
migrations create the schema, 10.4 the indexes); the copy script and
when to use it; rollback to SQLite while `server.db` exists.

### 10.7 -- Status

Scope: this plan.

What: status to `pending merge` when the PR opens, and `complete` (with
the date) in the same change that records the merge.

## Out of scope

- Moving the chunk storage (local disk to S3 or elsewhere).
- Moving attic off fredhub.
- Chunking settings; `attic_server.nix` defers those separately.
- Limiting how many CI jobs push at once. It would hide the SQLite limit
  rather than remove it.
- Reporting the two attic bugs upstream (the statistics-sensitive index
  from `m20260508`, and no index on `object.nar_id`). Worth doing, but it
  sends findings outside this repository, so it is the owner's to file.
