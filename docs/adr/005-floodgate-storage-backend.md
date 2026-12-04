# ADR-005: Floodgate storage — shelf WriteThrough with table owners

- **Status:** Accepted
- **Date:** 2026-07-14
- **Updated:** 2026-12-04
- **Related:** [ADR-001](https://github.com/tylerbutler/levee/blob/main/docs/adr/001-ets-public-access.md) (public ETS access),
  [ADR-004](004-coexisting-client-stacks.md) (Levee and Floodgate are decoupled,
  independently supported server stacks)

## Context

Floodgate (the Gleam Routerlicious-compatible server) needs storage for
documents, ops, summaries, and git-like Historian objects (blobs/trees/commits/
refs). It previously used a hand-written raw-ETS FFI (`floodgate_store_ffi.erl`),
in-memory only (VM lifetime), exposed via `store.ets()`. The goal was to move
Floodgate onto [shelf](https://github.com/tylerbutler/shelf) (typed ETS + DETS)
— the same library `levee_storage` uses — for persistence and type safety.

Two existing constraints shaped the design:

- **ADR-004** keeps Levee and Floodgate as independent, decoupled server stacks.
  Floodgate storage must not couple into `levee_storage`.
- Floodgate models storage as a **value** — `store.Backend`, a record of
  closures — deliberately "not a process-global selection" (per `store.gleam`).
  Document operations must not be serialized through one global mailbox.
  Shared refs, tenant credentials, and admin records need a single writer.

## Decision

1. **Floodgate uses shelf as separate code.** `floodgate/shelf_store.gleam` is
   its own `store.Backend` implementation over shared shelf tables, keeping
   Floodgate's topic/tenant key model and the existing closure seam. It does not
   wire into `levee_storage` and does not introduce a shared storage library.

2. **Storage stays a value; table ownership is supervised.** A shared
   owner opens the shelf tables and publishes the current handles through a
   named public ETS registry. `store.Backend` closures resolve that registry on
   each read, so the same value survives an owner restart. Shared mutations
   resolve the owner's name and run in its mailbox. Document data has separate
   owners and files as described in [ADR-010](010-per-document-storage.md).

3. **Protected shared tables.** The shared `refs`, `refs_index`, `tenants`,
   `admin_users`, and `admin_sessions` tables retain shelf's owner-only writes.
   Reads stay direct ETS lookups. The shared owner serializes the full mutation,
   including tenant lookup plus secret replacement and ref plus index writes.
   This replaces the original public-table decision for these shared tables.

4. **WriteThrough, not WriteBack.** The owner has no periodic save
   loop. Tables open in `WriteThrough` mode so every write reaches DETS
   immediately and can be reloaded when the owner restarts.

## Guarantees and limits

- **Shared read-modify-write operations are serialized.** Concurrent creates
  for one ref cannot both succeed. An existing ref conflicts even when its SHA
  matches. Rotating different secret slots retains both replacements, and
  rotation cannot restore a tenant removed by an earlier deletion.
- **Decoupled per ADR-004.** No shared code or deployment coupling with
  `levee_storage`; the two stacks independently depend on shelf.
- **Ordered persistence, not transactions.** WriteThrough updates DETS before
  ETS. A single owner prevents concurrent writers from reversing those orders.
  Ref and index updates are separate writes: an error can leave the first
  persisted without the second. The caller receives an error, not success.
  Readers can observe intermediate state; this is not cross-table isolation
  or a guarantee against storage-device failure.
- **Restartable handles.** The registry is named after the owner's existing
  `process.Name`, so it costs no new dynamic atom and is recreated under the
  same name after a crash. Reads retry missing handles or `TableClosed` for
  five seconds. Writes retry only when no request was sent. A dispatched write
  is never replayed after a timeout, owner exit, or storage error, because it
  may have partially persisted.
- **Ref-index recovery checks membership.** Startup inserts an index entry for
  every persisted ref, regardless of table counts. Stale index entries cannot
  hide missing entries, and list reads skip entries whose ref is absent.

## Consequences

- **Writes are bounded by DETS/disk-layer I/O, not ETS/memory speed.** Reads
  stay memory-speed (ETS); only the write path pays the cost. Acceptable at
  current load. If per-message op writes become a bottleneck, the remedy is the
  WriteBack upgrade under "Alternatives".
- **Config:** data directory via `FLOODGATE_DATA_DIR` (default
  `priv/floodgate_data`), gitignored along with the test data dirs.
- `memory_store` remains for tests and embedding; `session.start()` defaults to
  it (ephemeral), while the standalone runtime (`serve`/`main`) uses shelf.
- `shelf_store.new/1` is internal and test-only. Supported standalone and
  embedded shelf runtimes use `shelf_store.supervised/1`.

## Known risks

1. **Partial persistence.** A failed write can have changed durable state.
   Callers must inspect current state before deciding whether to submit another
   mutation. Restart repairs missing ref-index entries, not arbitrary disk
   corruption or multi-table transactions.
2. **Bounded recovery window.** Reopening large DETS tables may take longer than
   five seconds. A call that outlasts the recovery window fails its caller
   rather than blocking forever or returning a false default.
3. **No save lifecycle.** Fine under WriteThrough, but it is the reason
   WriteBack is not available today.

## Alternatives considered

### Shared storage abstraction (one library behind both stacks)

ADR-004 explicitly permits sharing storage abstractions, and this would remove
duplication. **Rejected (for now)** because the two backends have different key
models (Floodgate `topic`/`tenant` strings vs `levee_storage` `(tenant,
document)` tuples) and data shapes (bare tuples vs typed records). Forcing a
common interface today is premature and would add another external pinned
dependency to govern.

### Wire Floodgate into `levee_storage`

**Rejected:** couples the two server stacks, contrary to ADR-004.

### Operation-serving storage actor + WriteBack

The way to reclaim memory-speed, batched writes: an owner process holds the
tables and flushes ETS→DETS periodically and on shutdown (mirroring
`GleamETS`'s 30s `:periodic_save` + `terminate`). **Rejected for now** — it adds
a save loop for a throughput problem we do not have yet. Shared writes use
an owner mailbox for correctness without changing the persistence mode;
document data does not pass through that mailbox. A WriteBack
actor remains a possible upgrade path if writes become disk-bound; it trades a
small crash-durability window for write throughput.

## Follow-ups

- **Resolved (2026-08-24):** Floodgate takes its Socket.IO server codec and
  event vocabulary from dewdrop (`dewdrop/server`, `dewdrop/event`) rather
  than carrying copies; the Routerlicious argument shapes Floodgate needed were
  upstreamed there. Beryl, beryl_mist, and dewdrop track `main`, and the
  manifest resolves against the coordinator-free socket runtime.
- **Postgres backend** for Floodgate is not yet implemented (shelf is ETS+DETS).
- **WriteBack + storage actor** is the upgrade path if writes become disk-bound.
