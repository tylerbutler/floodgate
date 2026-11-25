# Plan: tenant routing in a BEAM cluster

Status: Proposed. Ship cross-node collaboration first. Add automatic failover only if losing a node must not take its tenants offline.

Alice should be able to open a document over Socket.IO on node A while Bob edits it over Phoenix on node B. Both use the same public URL. Floodgate routes their edits to one writer for the document; neither driver needs to know which node that is.

Keep ownership at the tenant level because documents in a tenant reuse [blobs and trees](adr/010-per-document-storage.md#decision). Within a tenant, each document still has its own sequence. beryl can distribute broadcasts and presence; it does not decide which node may assign the next sequence number.

## Phase 1: accept clients on any node, keep tenant owners fixed

1. **Put two connected BEAM nodes behind one public URL.** Give each node a stable internal name and its own exclusive Shelf volume. Set `FLOODGATE_PUBLIC_URL` to the same public address on both. The load balancer can send REST requests, Socket.IO connections, Phoenix connections, and reconnects to either node. It needs no sticky sessions.
2. **Keep the routing table inside Floodgate.** Give every node the same `tenant ID → owner node` configuration. Keep existing tenants and their volumes on the original node. Pilot with a new tenant: create it on the chosen owner through the [tenant management API](../README.md#tenant-management-api), then publish its assignment before giving clients access. Do not seed the same startup tenant on two nodes. Reject duplicate assignments and unknown tenants; never choose a new owner based on which peers are reachable.
3. **Route tenant requests before touching local state.** The receiving node keeps the socket and its codec. It sends joins, submissions, and leaves to the owner, which authenticates the client and runs the existing document actor. Route token minting, tenant administration, document creation, session discovery, delta reads, and summary and Git storage requests to the owner too. Changing only the actor lookup would miss reads such as [`session.since`](../src/floodgate/session.gleam), which goes straight to storage. Keep the single-node path local.
4. **Publish sequenced ops from the owner.** The owner stores the op before it acknowledges the submission and publishes the numbered op through beryl. The receiving node must not broadcast a second copy. Clients can recover a missed broadcast from the owner's stored history. For a targeted signal, record the node holding the recipient's live join and deliver it there. Clean up that registration and document membership when the join or its node goes away.

If a node cannot reach the owner, it reports the tenant as unavailable. It must not start a local writer or return an empty local history. Recover a failed owner on its original volume; before attaching that volume to a replacement, confirm the old process cannot write to it.

**Phase 1 is ready when:**

- A Socket.IO writer and a Phoenix writer on different nodes submit concurrent edits to the same document and see the same numbered history. A targeted signal reaches only its recipient.
- A client reconnects through the other node and loads the published summary plus later ops. A token for a second tenant with the same document ID cannot read or change the first tenant's document through either node.
- Cutting the link makes the non-owner refuse writes for the remote tenant while still serving its own. Restarting the owner on its volume preserves the last acknowledged edit.

## Phase 2: survive the loss of an owner

Keep the public URL and client behavior from phase 1. Change the internal route from `tenant → fixed node` to `tenant → shard → current leader`. A shard holds a set of tenants. Evaluate [Ra](https://github.com/rabbitmq/ra) with three nodes and one replicated log per shard, rather than a consensus group per document.

1. **Commit before acknowledging or broadcasting.** Send document mutations through the shard leader. Use committed log order to assign each document's sequence numbers. The leader must commit the edit on a majority (two of three) before notifying clients. An isolated former leader cannot commit writes; if no majority can communicate, writes stop. A retry after a lost reply must not append the same client op twice.
2. **Make the whole document recoverable.** Replicate or durably share the history, summaries, referenced Git objects, and tenant authentication data. Publish a summary pointer only after its objects can survive loss of the leader. A copy of the sequence counter is not enough, and two nodes must never open the same DETS files for writing.
3. **Pilot on a new tenant before moving existing ones.** For an existing tenant, stop writes on the old owner, transfer its data, and verify the last acknowledged sequence and published summary before enabling the shard. Do not switch back to a stale copy after the shard accepts writes.

**Phase 2 is ready when:**

- After the leader acknowledges an edit and goes offline, a client can reconnect through the majority, load the last summary and that edit, and submit a new edit with a higher sequence number.
- During a partition, the isolated former leader cannot acknowledge new writes. When it rejoins, all replicas agree on the history. Without a majority, the service reports writes as unavailable.
