# floodgate changelog

## v0.2.0 - 2026-12-04

### Breaking

- #### Recoverable server failures return errors.

Embedding APIs now report startup, recovery, and storage failures instead of
terminating their callers. Handle `Error` from these APIs before using their
`Ok` values. HTTP requests report unavailable storage without treating failed
reads as missing data.

Unwrap the startup results from `memory_store.new`, `shelf_store.new`, and
session constructors before using their handles. Storage callbacks and
session operations also return results. Replace storage `Error(Nil)` matches
with explicit `store.NotFound` and `store.Unavailable` handling where the API
returns `store.ReadError`.

Update imports from `floodgate/doc_state`, `floodgate/doc_store`, and
`floodgate/doc_registry` to `floodgate/document_state`,
`floodgate/document_store`, and `floodgate/document_registry`. Replace
abbreviated sequence-number identifiers with their expanded names.

### Changed

- Remove the client release PR, tagging, and npm publishing pipeline; keep the client workspace and compatibility tests.
- Upgrade Beryl to 0.6.0, its Mist adapter to 0.4.1, and Dewdrop to 0.2.0. Preserve socket write error details and report PubSub startup and presence update failures.
- Use Trellis for Gleam tasks, server changelogs, and release PRs; retain Just for repository coordination.

### Fixed

- #### Concurrent shared writes preserve refs and credentials.

Concurrent ref creation now has one winner, including when callers submit the
same SHA. Tenant secret rotations retain both slots and cannot restore a
deleted tenant. Shared ref, tenant, and admin writes are serialized so live
reads and reopened storage agree.

Storage failures return errors without replaying partially persisted writes.
Startup repairs missing ref-index entries even when stale entries inflate
the index count.
- Hide unsupported admin document and Git inspectors, keep password forms disabled until the server enables them, and correct client connection URLs and path encoding.
- #### HTTP body failures no longer create empty documents.

Oversized HTTP request bodies now return 413, and invalid UTF-8 or malformed
bodies return 400 instead of reaching document or summary storage as empty
payloads. The HTTP body limit remains 4,000,000 bytes.

RestLess tunneling is limited to supported Fluid REST paths. Admin, API,
authentication, and health routes are not rewritten. Tunneled authorization
remains supported, including headers with no space after the colon. The
`x-floodgate-restless-body` header no longer supplies request bodies.
- #### Orphaned document tables are evicted before active tables.

Idle sweeps now close document tables with missing registry entries. The
open-document limit also evicts these tables before active documents, even
when the monotonic clock returns negative timestamps. Stored document data
remains available when an evicted table is reopened.
- Keep presence snapshots and diffs in channel queue order when using Beryl 0.6.
- Recover acknowledged summary versions and enforce document-owned published history.
- Keep Socket.IO ping acknowledgments tied to top-level ping events, release outbound ping write budgets, and close connections when socket writes fail.
