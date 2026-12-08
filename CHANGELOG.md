# floodgate changelog

## v0.2.0 - 2026-12-08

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

- Correct admin session-expiry warnings, remove sign-in tokens from browser URLs, ignore stale page and session responses, retain child effects during API calls, and report failed logout attempts.
- Floodgate now authorizes document creation and git-ref PATCH before reading
ordinary request bodies, and session discovery and deltas before document
storage access. RestLess keeps its bounded envelope and tunneled credentials.
Early body-skipping rejections close the connection to prevent unread body
bytes from becoming subsequent HTTP requests.

Disabled token minting returns 404 for known and unknown tenants without
looking up tenant secrets. Missing read-only document files no longer evict
active tables at the open-file cap.
- #### Concurrent shared writes preserve refs and credentials.

Concurrent ref creation now has one winner, including when callers submit the
same SHA. Tenant secret rotations retain both slots and cannot restore a
deleted tenant. Shared ref, tenant, and admin writes are serialized so live
reads and reopened storage agree.

Storage failures return errors without replaying partially persisted writes.
Startup repairs missing ref-index entries even when stale entries inflate
the index count.
- Document eviction no longer races acknowledged writes. The table owner serializes
mutations and closes, retains live tables after failed closes for retry, and returns storage errors
instead of opening duplicate handles. Stale registry readers cannot replace or
delete a reopened document's handle, and owner death does not crash registry touches.
Close errors that have already torn down a table no longer leave its document
stuck on a closed handle.
- Hide unsupported admin document and Git inspectors, keep password forms disabled until the server enables them, and correct client connection URLs and path encoding.
- #### HTTP body failures no longer create empty documents.

Oversized HTTP request bodies now return 413, and invalid UTF-8 or malformed
bodies return 400 instead of reaching document or summary storage as empty
payloads. The HTTP body limit remains 4,000,000 bytes.

RestLess tunneling is limited to supported Fluid REST paths. Admin, API,
authentication, and health routes are not rewritten. Tunneled authorization
remains supported, including headers with no space after the colon. The
`x-floodgate-restless-body` header no longer supplies request bodies.
- OAuth attempts are bounded and expired admin sessions are removed.

The server rejects new OAuth attempts with HTTP 503 when 10,000 states are outstanding, without evicting valid attempts. State insertion must be acknowledged before redirecting, and expiry cleanup has a fixed work limit per attempt. Creating an admin session prunes expired sessions in both storage backends and persists shelf deletions.
- #### Orphaned document tables are evicted before active tables.

Idle sweeps now close document tables with missing registry entries. The
open-document limit also evicts these tables before active documents, even
when the monotonic clock returns negative timestamps. Stored document data
remains available when an evicted table is reopened.
- Presence changes stay within their document topic.

A socket can join several documents without overwriting its presence in another topic. Updates and topic leaves preserve the other registrations, while socket loss removes them all. Cleanup also works after the presence worker loses its local tracking state.
- Keep presence snapshots and diffs in channel queue order when using Beryl 0.6.
- Recover acknowledged summary versions and enforce document-owned published history.
- Fix runtime lifecycle failures that could leave sockets, presence, or document
sessions out of sync after a process restart. Storage restarts now re-seed the
configured tenant and close dependent sockets. Document actors remove clients
when their owning channels die, so ghost clients do not pin minimum sequence
numbers. Presence diffs fall back to room delivery when their first target has
closed. Actor reads return errors on failure, and runtime shutdown waits for
owned processes to exit.
- #### Unicode configuration and document recovery no longer crash runtime actors.

Environment values preserve native Unicode text decoded by OTP. Missing or
empty values, malformed UTF-8 getter names, and decoded values that cannot be
encoded as Unicode select the supplied default.
The setter rejects malformed UTF-8 names and values before a write.
This is not native-byte validation: OTP 28 returns malformed native UTF-8 as
an unmarked byte list, which Floodgate preserves as decoded text (raw FF
becomes U+00FF; truncated UTF-8 also becomes text, not the default).
The supported OTP environment APIs expose neither raw bytes nor fallback
status. Supply valid native Unicode configuration.
Calls to named actors send only to the monitored process,
not an unmonitored replacement. Failed document recovery and membership reads
return errors without crashing the actor. Failed initialization and head-ref
probes release empty session actors even when idle eviction is disabled.
- Keep Socket.IO ping acknowledgments tied to top-level ping events, release outbound ping write budgets, and close connections when socket writes fail.
- Keep completed summary ops visible to connected clients even when the request
times out. Align session call budgets with storage and recover idle-sweep races
only when the request was not admitted, without replaying mutations.
- Initial summaries preserve nested JSON nulls in Fluid blob content and Routerlicious quorum values. Unsupported values return an invalid-summary error instead of crashing during encoding.
