# Plan 10: Attic on PostgreSQL

- **Status:** stub, planned by the owner's decision (2026-12-02); nothing
  changed yet.
- **Depends on:** nothing. Plans 02, 06, 07 and 08 are incomplete, so
  completing ahead of them needs the same documented exception Plans
  03-05 and 09 took; decide at activation.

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
  the real PostgreSQL schema; pgloader then copies rows into it, casting
  to the target's types, and every `id` sequence is reset to the copied
  maximum.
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

## Approach

1. **PostgreSQL on fredhub.** `services.postgresql` with
   `ensureDatabases = [ "atticd" ]` and an `atticd` user owning it.
   Deployed while atticd keeps using SQLite. A PostgreSQL restart would
   take attic down as atticd's does, so it gets a
   `deployment.criticalUnits` entry like atticd's.
2. **Rehearsal.** Snapshot `server.db` with SQLite's `.backup` (safe
   while atticd runs, unlike copying the file and its WAL). Run
   `atticd --mode db-migrations` against a scratch database, pgloader
   the snapshot into it data-only, reset the sequences, and verify.
   Record how long the copy took; it sets the cut-over window.
3. **Cut-over**, while CI is quiet. Stop atticd, recreate the `atticd`
   database, run the migrations and the copy for real, reset the
   sequences, deploy `database.url =
   "postgresql:///atticd?host=/run/postgresql"`, start atticd, and verify
   as in "Verifying a change" in `agent-docs/ATTIC_OPERATIONS.md`. The
   fleet substitutes from cache.nixos.org meanwhile.
4. **Garbage collection.** With PostgreSQL's cap, revisit the 15-minute
   interval and its comment in `attic_server.nix`.
5. **Runbook.** Add the PostgreSQL facts to
   `agent-docs/ATTIC_OPERATIONS.md` (Procedure C creates a PostgreSQL
   database too), and note there how to roll back.

## Open questions

Decide at activation:

1. **Merge order.** Complete ahead of Plans 02, 06, 07 and 08 as a
   documented exception, or wait?
2. **The cut-over window.** When CI is quiet enough to stop atticd for
   the copy (the rehearsal says how long).
3. **Keeping SQLite.** How long `server.db` stays after the cut-over
   before it is deleted.
4. **The GC interval.** What it becomes once batches are no longer 500
   (step 4).

## Out of scope

- Moving the chunk storage (local disk to S3 or elsewhere).
- Moving attic off fredhub.
- Chunking settings; `attic_server.nix` defers those separately.
- Limiting how many CI jobs push at once. It would hide the SQLite limit
  rather than remove it.
