# ADR-011: Derive summary heads from the document pointer

- **Status:** Proposed
- **Date:** 2026-12-02
- **Amends:** [ADR-010](010-per-document-storage.md): the stored head refs in
  decision 2, the legacy read fallback in decision 3, the "Published history
  and recovery" section, and the "Legacy objects remain readable" consequence
- **Related:** [ADR-005](005-floodgate-storage-backend.md) (shelf storage),
  [ADR-009](009-floodgate-standalone-repo.md) (Levee parity surface)

## Context

We asked if Floodgate could store something simpler than git blobs and trees.
The answer is no for the objects. The answer is yes for the metadata around
them.

### The wire protocol sets the object model

Both supported drivers use the Historian git REST API. We read the installed
driver code to find what each one needs.

- **routerlicious-driver 2.81.1** uses the shredded upload path, which is its
  default policy. It calculates the git blob hash of each blob and asserts
  that the server returns the same SHA (`summaryTreeUploadManager.js`). It
  does not upload a blob whose hash is in its cache. Thus blob IDs must be git
  blob hashes.
- The same driver uploads each subtree before the summarize op. It changes
  summary handles into tree IDs from the previous snapshot. Thus the server
  must store trees by ID and list them recursively.
- To find versions, the official driver calls `GET /commits?sha=&count=`.
  **levee-driver 0.1.2** calls `GET refs/heads/<id>` and
  `GET /git/commits/:sha`, and it posts its own commits.
- Whole-summary upload (`/git/summaries`) cannot replace this path. It is not
  the default policy, levee-driver does not use it, and its payloads still
  contain handles into the previous tree.

The stored form is already small. silt hashes trees and commits as the SHA-1
of their JSON body. Only blobs use the git hash. Storage is a `sha → JSON`
key-value store plus a summary pointer.

### The metadata had three sources of truth

ADR-010 stored the published head in three places:

1. the summary pointer in the document file,
2. `refs/heads/<id>` in the shared refs table, which is a different DETS file,
3. the server `summaryAck` in the op log.

Publication wrote the objects, the proposal, the ack, the pointer, and then
the ref. No write was atomic across files, so the code had to reconcile the
copies: `publish_summary_ref`, `reconcile_summary_ref`, a ref probe in
`published_summary`, a ref repair at each recovery, and tests for partial ref
writes.

Recovery also compared each ack with its proposal op, and it walked and
re-hashed each commit chain. It copied tenant-scoped commits from older
releases into the document (`adopt_commits`). Reads fell back to
document-scoped blobs and trees, and to the old shared `objects.dets`. ADR-010
records that there was no deployed data. There are still no release tags.

## Decision

1. **The pointer is the only stored head.** Publication writes the objects,
   the proposal, the ack, and the pointer. It does not write
   `refs/heads/<id>`. Reads derive that ref from the pointer:
   - `GET refs/heads/<own id>` already used `session.published_summary`. It
     does not change.
   - `GET /git/refs` adds the caller's own head from
     `session.published_summary`. It ignores a stored row with that name. It
     still removes the heads of other documents that exist.
   - Recovery and document creation do not write or delete refs.

2. **Client ref writes keep their rules.** A client cannot write its own head
   or the head of a document that exists (403). A client can still write
   generic refs, which include `refs/heads/<id>` for a document that does not
   exist. The conformance suite needs this. When that document is created
   later, the row becomes invisible: own-head reads use the pointer, foreign
   reads return 404, and lists remove the row.

3. **Recovery trusts server acks.** The published head is the newer, by
   proposal sequence number, of the stored pointer and the latest
   `summaryAck` that:
   - has a null client ID and a client sequence number of -1, which only the
     server writes, and
   - names a commit that exists in the document's namespace.

   Recovery logs and skips an ack that fails either test. A pointer whose
   commit is missing is an error (503). Recovery repairs a pointer that lags
   an ack, as before.

   We removed these checks from recovery: the proposal lookup, the
   ack/proposal sequence checks, the commit-parent check, the
   same-sequence conflict check, and the full chain walk. History reads still
   walk and verify the chain (`git.published_chain`), so a damaged chain
   still returns 503 there.

4. **The legacy paths are removed.**
   - `git.fetch` reads blobs and trees from the tenant namespace only.
   - Recovery reads commits from the document namespace only. It does not
     adopt tenant-scoped commits.
   - Shelf does not open `objects.dets`.

## Why this is acceptable

- One stored copy cannot disagree with itself, so no repair code is
  necessary.
- The pointer and the op log are in the same document file. Publication
  writes the ack before the pointer. After a crash, the pointer can lag the
  log, but it cannot lead it. Recovery already handles the lag.
- The removed checks gave protection against damaged storage, not against
  client input. Every client op is stored with the connection's client ID
  (`document_channel.sequenced_op_json`), so a client cannot write a
  server-authored ack. The server builds each summary commit itself, after it
  checks the head and the parents.
- A refs-table outage cannot stop publication or head reads.
- There is no deployed data, so the removal of the legacy reads loses
  nothing.

## Consequences

- Removed code: `git.recovery_chain`, `git.adopt_commits`,
  `git.publish_summary_ref`, `git.reconcile_summary_ref`,
  `session.reconcile_ref`, the ref probe in `session.published_summary`, the
  shared `objects.dets` table, and the document-scoped read fallback.
- A data directory from a build before ADR-010 loses its old shared objects.
  ADR-010 already dropped the ops of such a directory.
- Head rows that older builds wrote to `refs.dets` stay on disk. They are
  hidden as described in decision 2, and nothing reads them.
- `GET /git/trees/<commit sha>` and `GET /git/blobs/<commit sha>` return 404.
  Before, the fallback could reach the commit.
- New tests replace the tests for ref repair, legacy adoption, and the removed
  ack checks. The new tests show that the head is never stored, that ref
  outages do not affect heads, that tenant-scoped commits are not adopted, and
  that a caller's ref list contains its own head. The Shelf runtime opens 6
  DETS files, not 7.

## What does not change

- Generic refs, their table, and their index stay, for parity with Levee's
  GitController (ADR-009). Neither driver reads generic refs, so their
  removal is a separate decision.
- Blobs, trees, commits, and the REST response shapes do not change.

## Alternatives considered

### Store one snapshot per version and build git responses on read

**Rejected.** Blobs and trees arrive before a version exists, so a
`sha → object` store is still necessary. This adds a layer and removes
nothing.

### Whole-summary upload (`/git/summaries`)

**Rejected as a replacement**, for the reasons in Context. It could be added
later as an extra path.

### Write the pointer before the ack

With this order, recovery would not need the op log. **Rejected:** a crash
between the two writes leaves a head with no ack. A connected summarizer then
proposes against the old head and gets a nack until it reloads.

### Remove generic refs as well

**Deferred.** See "What does not change".
