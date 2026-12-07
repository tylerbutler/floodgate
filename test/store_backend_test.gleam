import exception
import floodgate
import floodgate/document_registry
import floodgate/document_state
import floodgate/document_store
import floodgate/git
import floodgate/memory_store
import floodgate/session
import floodgate/shelf_store
import floodgate/store
import floodgate_test
import gleam/bit_array
import gleam/crypto
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleeunit/should
import runtime_test_support as runtime
import shared_store_test_support as shared
import shelf
import shelf/bag
import shelf/set
import summary_fixture

/// A fresh, unique on-disk data directory so each run starts from empty DETS
/// (shelf persists via WriteThrough, so reused dirs would leak state between
/// runs). Lives under build/, which is gitignored and cleaned by `gleam clean`.
fn unique_directory() -> String {
  "build/floodgate_shelf_test/"
  <> { crypto.strong_random_bytes(8) |> bit_array.base16_encode }
}

type RuntimeObservation {
  RuntimeObservation(
    existing: Bool,
    roster: List(#(String, String)),
    initial_ops: List(#(Int, String)),
    summary: #(String, Int),
    current_sequence_number: Int,
    deltas_json: String,
    blob_json: String,
    refs_json: String,
  )
}

pub fn shelf_backend_satisfies_storage_boundary_test() -> Nil {
  assert_backend_contract(
    { shelf_store.new(unique_directory()) |> should.be_ok },
    "document:backend-contract:shelf",
    "backend-contract-shelf",
  )
}

pub fn actor_memory_backend_satisfies_storage_boundary_test() -> Nil {
  assert_backend_contract(
    { memory_store.new() |> should.be_ok },
    "document:backend-contract:memory",
    "backend-contract-memory",
  )
}

pub fn shelf_recovers_acknowledged_summary_history_test() -> Nil {
  floodgate_test.assert_summary_recovery({
    shelf_store.new(unique_directory()) |> should.be_ok
  })
}

pub fn shelf_derives_document_heads_test() -> Nil {
  floodgate_test.assert_document_heads({
    shelf_store.new(unique_directory()) |> should.be_ok
  })
}

pub fn shelf_preserves_document_commit_ownership_test() -> Nil {
  floodgate_test.assert_commit_ownership({
    shelf_store.new(unique_directory()) |> should.be_ok
  })
}

pub fn shelf_recovers_failed_publication_after_closing_document_files_test() -> Nil {
  setenv("FLOODGATE_MAX_OPEN_DOCUMENTS", "1")
  let backend = {
    shelf_store.new(unique_directory()) |> should.be_ok
  }
  setenv("FLOODGATE_MAX_OPEN_DOCUMENTS", "")
  floodgate_test.assert_publication_failure_prefixes(backend)
}

/// The memory backend's actor holds every document, op, and ref for the
/// runtime, so before it was supervised its death left every `store.*` call
/// timing out forever with nothing to restart it. Its state does not survive —
/// there is nothing to rehydrate an in-memory store from — but the *service*
/// does, and the `Backend` closures keep working because they resolve the
/// actor's name at call time rather than capturing a `Subject`.
pub fn supervised_memory_backend_restarts_after_a_crash_test() -> Nil {
  let name = memory_store.new_name()
  let backend = memory_store.from_name(name)
  let assert Ok(#(_channels, document_session)) =
    floodgate.start_with_backend(
      "memory-restart",
      "memory-restart-secret",
      backend,
    )

  let topic = "document:memory-restart:doc"
  session.join(document_session, topic, "before-restart") |> should.be_ok
  let old_owner = session.owner(document_session) |> should.be_ok
  let assert Ok(Nil) = store.put_document(backend, topic)
  { store.has_document(backend, topic) |> should.be_ok } |> should.be_true

  let assert Ok(pid) = process.subject_owner(process.named_subject(name))
  process.kill(pid)

  // The supervisor restarts it under the same name; the same `Backend` value
  // still reaches it.
  await_restart(name, pid, 100)
  runtime.await(
    fn() {
      case session.owner(document_session) {
        Ok(owner) ->
          owner != old_owner
          && case store.get_tenant_secrets(backend, "memory-restart") {
            Ok(#(secret, _)) -> secret == "memory-restart-secret"
            Error(_) -> False
          }
        Error(Nil) -> False
      }
    },
    100,
  )
  session.clients(document_session, topic) |> should.equal(Ok([]))
  session.sequence_number(document_session, topic) |> should.equal(Ok(0))
  { store.has_document(backend, topic) |> should.be_ok } |> should.be_false
  let assert Ok(Nil) = store.put_document(backend, topic)
  { store.has_document(backend, topic) |> should.be_ok } |> should.be_true
}

pub fn supervised_shelf_backend_restarts_and_rehydrates_test() -> Nil {
  let directory = unique_directory()
  let name = shelf_store.new_name()
  let backend = shelf_store.from_name(name, directory)
  let tenant = "shelf-restart"
  let topic = store.topic(tenant, "doc")
  let assert Ok(#(_channels, document_session)) =
    floodgate.start_with_backend(tenant, "shelf-restart-secret", backend)
  let old_session_owner = session.owner(document_session) |> should.be_ok

  { session.create(document_session, topic) |> should.be_ok } |> should.be_false
  { session.join(document_session, topic, "c1") |> should.be_ok }
  |> should.be_true
  let assert session.Assigned(1, _) = {
    session.submit(document_session, topic, "c1", 1, 0, "durable-op")
    |> should.be_ok
  }
  let summary_tree = summary_fixture.tree(backend, topic, "summary")
  let summary_sha =
    summary_fixture.commit(backend, topic, summary_tree, [], "summary")
  let assert Ok(Nil) = store.put_summary(backend, topic, summary_sha, 1)
  let assert Ok(Nil) = store.put_object(backend, topic, "blob-1", "blob-body")
  store.create_ref(backend, tenant, "refs/heads/main", "blob-1")
  |> should.equal(Ok(True))

  let assert Ok(pid) = process.subject_owner(process.named_subject(name))
  process.kill(pid)

  // Durable document data survives the dependent document-store restart.
  { store.get_ops(backend, topic) |> should.be_ok }
  |> should.equal([#(1, "durable-op")])
  let restarted_pid = await_shelf_restart(name, pid, 500)
  { restarted_pid == pid } |> should.be_false
  runtime.await(
    fn() {
      case session.owner(document_session) {
        Ok(owner) -> owner != old_session_owner
        Error(Nil) -> False
      }
    },
    500,
  )

  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(1)
  store.get_summary(backend, topic) |> should.equal(Ok(#(summary_sha, 1)))
  store.get_object(backend, topic, "blob-1") |> should.equal(Ok("blob-body"))
  { store.list_refs(backend, tenant) |> should.be_ok }
  |> should.equal([#("refs/heads/main", "blob-1")])
  store.create_ref(backend, tenant, "refs/heads/main", "replacement")
  |> should.equal(Ok(False))
  store.create_ref(backend, tenant, "refs/heads/next", "blob-1")
  |> should.equal(Ok(True))
}

pub fn supervised_shelf_backends_use_independent_names_test() -> Nil {
  let first = shelf_store.from_name(shelf_store.new_name(), unique_directory())
  let second = shelf_store.from_name(shelf_store.new_name(), unique_directory())
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> store.supervise(first)
    |> store.supervise(second)
    |> static_supervisor.start

  let assert Ok(Nil) = store.put_document(first, "document:first:doc")
  let assert Ok(Nil) = store.put_document(second, "document:second:doc")

  { store.has_document(first, "document:first:doc") |> should.be_ok }
  |> should.be_true
  { store.has_document(first, "document:second:doc") |> should.be_ok }
  |> should.be_false
  { store.has_document(second, "document:first:doc") |> should.be_ok }
  |> should.be_false
  { store.has_document(second, "document:second:doc") |> should.be_ok }
  |> should.be_true
}

fn await_restart(
  name: process.Name(memory_store.Message),
  old: process.Pid,
  attempts: Int,
) -> Nil {
  case attempts <= 0 {
    True -> panic as "memory store was not restarted"
    False ->
      case process.subject_owner(process.named_subject(name)) {
        Ok(pid) if pid != old -> Nil
        Ok(_) | Error(_) -> {
          process.sleep(10)
          await_restart(name, old, attempts - 1)
        }
      }
  }
}

fn await_shelf_restart(
  name: process.Name(shelf_store.Message),
  old: process.Pid,
  attempts: Int,
) -> process.Pid {
  case attempts <= 0 {
    True -> panic as "shelf store was not restarted"
    False ->
      case process.subject_owner(process.named_subject(name)) {
        Ok(pid) if pid != old -> pid
        Ok(_) | Error(_) -> {
          process.sleep(10)
          await_shelf_restart(name, old, attempts - 1)
        }
      }
  }
}

/// Refs are served through a bag index rather than a full table scan. Opening
/// must fill a missing or partial index left by an older version or interrupted
/// startup. Ops need no shared index now that they live in `document_store`.
pub fn shelf_backend_rebuilds_partial_ref_index_on_open_test() -> Nil {
  let directory = unique_directory()
  let tenant = "reindex"

  let assert Ok(Nil) = ensure_directory(directory)
  let refs =
    open_table(directory, "floodgate_refs", "refs.dets", string_pair_key())
  let assert Ok(Nil) =
    set.insert(into: refs, key: #(tenant, "refs/heads/main"), value: "main-sha")
  let assert Ok(Nil) =
    set.insert(into: refs, key: #(tenant, "refs/heads/next"), value: "next-sha")
  let assert Ok(Nil) = set.close(refs)
  let refs_index =
    open_bag_table(
      directory,
      "floodgate_refs_index",
      "refs_index.dets",
      decode.string,
      decode.string,
    )
  let assert Ok(Nil) =
    bag.insert(into: refs_index, key: tenant, value: "refs/heads/main")
  let assert Ok(Nil) = bag.close(refs_index)

  let reopened = {
    shelf_store.new(directory) |> should.be_ok
  }
  { store.list_refs(reopened, tenant) |> should.be_ok }
  |> should.equal([
    #("refs/heads/main", "main-sha"),
    #("refs/heads/next", "next-sha"),
  ])
}

/// Reading a document that was never written must not bring it into existence.
///
/// Opening a shelf table creates its DETS file, so without the read/write split
/// in `document_store.open` a `get_ops` — reachable from unauthenticated REST paths
/// via `session.exists` — would create a file, make `has_document` true, and let
/// an unauthenticated caller litter the data directory.
pub fn shelf_backend_reads_do_not_create_documents_test() -> Nil {
  let backend = {
    shelf_store.new(unique_directory()) |> should.be_ok
  }
  let topic = "document:cold/tenant:never-written"

  { store.get_ops(backend, topic) |> should.be_ok } |> should.equal([])
  store.get_summary(backend, topic) |> should.equal(Error(store.NotFound))
  store.get_object(backend, topic, "some-sha")
  |> should.equal(Error(store.NotFound))
  { store.has_document(backend, topic) |> should.be_ok } |> should.be_false

  // A write is what creates it.
  let assert Ok(Nil) = store.put_document(backend, topic)
  { store.has_document(backend, topic) |> should.be_ok } |> should.be_true
}

/// Document ids are client-supplied and unbounded. Hex-encoding the path
/// components means traversal, separators, unicode, and length are all handled
/// by one code path rather than a sanitising conditional.
pub fn shelf_backend_stores_hostile_document_ids_test() -> Nil {
  let backend = {
    shelf_store.new(unique_directory()) |> should.be_ok
  }
  let hostile = [
    "../../escape",
    "with/slash",
    "with:colon:parts",
    "ünïcødé-🌊",
    "",
  ]

  list.each(hostile, fn(document_id) {
    let topic = store.topic("hostile", document_id)
    let assert Ok(Nil) = store.put_op(backend, topic, 1, "body-" <> document_id)
    { store.get_ops(backend, topic) |> should.be_ok }
    |> should.equal([#(1, "body-" <> document_id)])
  })

  // Each landed in its own file rather than colliding into one.
  list.each(hostile, fn(document_id) {
    {
      store.get_ops(backend, store.topic("hostile", document_id))
      |> should.be_ok
    }
    |> list.length
    |> should.equal(1)
  })
}

/// Evicting a document's table must be invisible: it is a cache drop, not a
/// delete, because `WriteThrough` already put every write on disk.
///
/// Driven through the open-file cap rather than the idle timer so it is
/// deterministic — with room for one table, opening a second evicts the first,
/// and reading the first back has to reopen it. This is the close-then-reopen
/// path ADR-005 recorded as untestable ("the closure interface has no
/// `close()`"), which per-document tables finally make reachable.
pub fn document_store_reopens_evicted_documents_test() -> Nil {
  setenv("FLOODGATE_MAX_OPEN_DOCUMENTS", "1")
  let document_store = {
    document_store.started(unique_directory()) |> should.be_ok
  }
  setenv("FLOODGATE_MAX_OPEN_DOCUMENTS", "")

  let first = store.topic("evict", "first")
  let second = store.topic("evict", "second")

  let assert Ok(Nil) =
    document_store.put_op(document_store, first, 1, "first-body")
  let assert Ok(Nil) =
    document_store.put_summary(document_store, first, "first-summary", 1)
  let assert Ok(Nil) =
    document_store.put_object(
      document_store,
      first,
      "first-sha",
      "first-object",
    )
  document_store.open_count(document_store) |> should.equal(1)

  // Opening the second document is what pushes the first out.
  let assert Ok(Nil) =
    document_store.put_op(document_store, second, 1, "second-body")
  document_store.open_count(document_store) |> should.equal(1)

  // So this can only be answered by reopening the closed file.
  { document_store.get_ops(document_store, first) |> should.be_ok }
  |> should.equal([#(1, "first-body")])
  document_store.get_summary(document_store, first)
  |> should.equal(Ok(#("first-summary", 1)))
  document_store.get_object(document_store, first, "first-sha")
  |> should.equal(Ok("first-object"))
  { document_store.exists(document_store, first) |> should.be_ok }
  |> should.be_true

  // And it went both ways — the second survived being evicted in turn.
  { document_store.get_ops(document_store, second) |> should.be_ok }
  |> should.equal([#(1, "second-body")])
}

/// A document survives the process that wrote it.
///
/// Simulates a restart honestly: the idle sweep closes every file first, so the
/// second store opens the same directory cold and can only answer from DETS.
/// This is the cross-restart durability ADR-005 listed as untestable.
pub fn document_store_reads_back_documents_after_a_restart_test() -> Nil {
  let directory = unique_directory()
  setenv("FLOODGATE_DOC_IDLE_MS", "100")
  let before = {
    document_store.started(directory) |> should.be_ok
  }
  setenv("FLOODGATE_DOC_IDLE_MS", "")

  let topic = store.topic("restart", "doc")
  let assert Ok(Nil) = document_store.put_marker(before, topic)
  let assert Ok(Nil) = document_store.put_op(before, topic, 1, "survives")
  let assert Ok(Nil) =
    document_store.put_summary(before, topic, "summary-sha", 1)
  let assert Ok(Nil) =
    document_store.put_object(before, topic, "obj-sha", "object-body")

  // Let the sweep close the file, so nothing is left open for the next store.
  process.sleep(300)
  document_store.open_count(before) |> should.equal(0)

  let after = {
    document_store.started(directory) |> should.be_ok
  }
  { document_store.exists(after, topic) |> should.be_ok } |> should.be_true
  { document_store.get_ops(after, topic) |> should.be_ok }
  |> should.equal([#(1, "survives")])
  document_store.get_summary(after, topic)
  |> should.equal(Ok(#("summary-sha", 1)))
  document_store.get_object(after, topic, "obj-sha")
  |> should.equal(Ok("object-body"))

  // And a document that was never written is still absent.
  {
    document_store.exists(after, store.topic("restart", "other"))
    |> should.be_ok
  }
  |> should.be_false
}

/// The idle sweep closes tables nobody has touched. Same guarantee as above,
/// reached through the timer rather than the cap.
pub fn document_store_evicts_idle_documents_test() -> Nil {
  setenv("FLOODGATE_DOC_IDLE_MS", "100")
  let document_store = {
    document_store.started(unique_directory()) |> should.be_ok
  }
  setenv("FLOODGATE_DOC_IDLE_MS", "")

  let topic = store.topic("idle", "doc")
  let assert Ok(Nil) = document_store.put_op(document_store, topic, 1, "body")
  document_store.open_count(document_store) |> should.equal(1)

  // Two full windows: the sweep runs at half the window, so one window is not
  // enough to guarantee it has fired.
  process.sleep(300)
  document_store.open_count(document_store) |> should.equal(0)

  { document_store.get_ops(document_store, topic) |> should.be_ok }
  |> should.equal([#(1, "body")])
  document_store.open_count(document_store) |> should.equal(1)
}

pub fn document_store_sweeps_orphans_before_negative_live_timestamps_test() -> Nil {
  let #(documents, owner, registry) = eviction_test_store("0")
  let orphan = store.topic("orphan-sweep", "orphan")
  let live = store.topic("orphan-sweep", "live")
  let assert Ok(Nil) = document_store.put_op(documents, orphan, 1, "orphan")
  let assert Ok(Nil) = document_store.put_op(documents, live, 1, "live")
  let assert [#(_, #(orphan_table, _))] = registry_lookup(registry, orphan)
  let assert [#(_, #(live_table, timestamp))] = registry_lookup(registry, live)
  { timestamp < -1 } |> should.be_true
  let assert True = registry_insert(registry, #(live, #(live_table, -1)))
  let assert True = registry_delete(registry, orphan)

  let name = document_store_name(owner) |> should.be_ok
  let subject = process.named_subject(name)
  process.send(subject, document_store.Sweep)
  let reply = process.new_subject()
  process.send(subject, document_store.Open(live, False, reply))
  process.receive(reply, 1000) |> should.be_ok |> should.be_ok
  set.to_list(orphan_table) |> should.equal(Error(shelf.TableClosed))
  set.to_list(live_table)
  |> should.be_ok
  |> should.equal([
    #(#("o", "1"), "live"),
  ])
  process.kill(owner)
}

pub fn document_store_evicts_orphans_before_negative_live_timestamps_test() -> Nil {
  let #(documents, owner, registry) = eviction_test_store("3")
  let orphan = store.topic("orphan-lru", "orphan")
  let older = store.topic("orphan-lru", "older")
  let newer = store.topic("orphan-lru", "newer")
  let next = store.topic("orphan-lru", "next")
  let assert Ok(Nil) = document_store.put_op(documents, orphan, 1, "orphan")
  let assert Ok(Nil) = document_store.put_op(documents, older, 1, "older")
  let assert Ok(Nil) = document_store.put_op(documents, newer, 1, "newer")
  let assert [#(_, #(orphan_table, _))] = registry_lookup(registry, orphan)
  let assert [#(_, #(older_table, _))] = registry_lookup(registry, older)
  let assert [#(_, #(newer_table, _))] = registry_lookup(registry, newer)
  let assert True = registry_insert(registry, #(older, #(older_table, -100)))
  let assert True = registry_insert(registry, #(newer, #(newer_table, -10)))
  let assert True = registry_delete(registry, orphan)

  let assert Ok(Nil) = document_store.put_op(documents, next, 1, "next")
  set.to_list(orphan_table) |> should.equal(Error(shelf.TableClosed))
  set.to_list(older_table) |> should.be_ok
  set.to_list(newer_table) |> should.be_ok
  document_store.open_count(documents) |> should.equal(3)

  let assert [#(_, #(next_table, _))] = registry_lookup(registry, next)
  let assert True = registry_insert(registry, #(next, #(next_table, -1)))
  let assert Ok(Nil) =
    document_store.put_op(
      documents,
      store.topic("orphan-lru", "last"),
      1,
      "last",
    )
  set.to_list(older_table) |> should.equal(Error(shelf.TableClosed))
  set.to_list(newer_table) |> should.be_ok
  document_store.get_ops(documents, orphan)
  |> should.equal(Ok([#(1, "orphan")]))
  process.kill(owner)
}

fn eviction_test_store(
  max_open: String,
) -> #(document_store.DocumentStore, process.Pid, runtime.EtsTable) {
  eviction_test_store_at(unique_directory(), max_open)
}

pub fn document_store_missing_reads_at_cap_preserve_the_live_table_test() -> Nil {
  let directory = unique_directory()
  let #(documents, owner, registry) = eviction_test_store_at(directory, "1")
  use <- exception.defer(fn() { stop_document_owner(owner, directory) })
  let live = store.topic("missing-at-cap", "live")
  let missing = store.topic("missing-at-cap", "missing")
  let assert Ok(Nil) = document_store.put_op(documents, live, 1, "live-op")
  let assert [#(_, entry)] = registry_lookup(registry, live)
  let table = entry.0

  document_store.get_ops(documents, missing) |> should.equal(Ok([]))
  document_store.get_summary(documents, missing)
  |> should.equal(Error(store.NotFound))
  document_store.get_object(documents, missing, "sha")
  |> should.equal(Error(store.NotFound))
  document_store.has_marker(documents, missing) |> should.equal(Ok(False))

  document_store.exists(documents, missing) |> should.equal(Ok(False))
  document_store.open_count(documents) |> should.equal(1)
  registry_lookup(registry, live) |> should.equal([#(live, entry)])
  set.to_list(table)
  |> should.be_ok
  |> should.equal([#(#("o", "1"), "live-op")])
}

pub fn document_store_file_inspection_errors_at_cap_preserve_the_live_table_test() -> Nil {
  let directory = unique_directory()
  let #(documents, owner, registry) = eviction_test_store_at(directory, "1")
  use <- exception.defer(fn() { stop_document_owner(owner, directory) })
  let live = store.topic("inspection-at-cap", "live")
  let damaged = store.topic("inspection-at-cap", "damaged")
  let assert Ok(Nil) = document_store.put_op(documents, live, 1, "live-op")
  let assert [#(_, entry)] = registry_lookup(registry, live)
  let path =
    directory
    <> "/documents/t"
    <> { bit_array.from_string("inspection-at-cap") |> bit_array.base16_encode }
    <> "/d"
    <> { bit_array.from_string("damaged") |> bit_array.base16_encode }
    <> ".dets"
  let assert Ok(Nil) = ensure_directory(path)

  document_store.get_ops(documents, damaged) |> should.equal(Error(Nil))
  document_store.get_summary(documents, damaged)
  |> should.equal(Error(store.Unavailable))
  document_store.get_object(documents, damaged, "sha")
  |> should.equal(Error(store.Unavailable))
  document_store.open_count(documents) |> should.equal(1)
  registry_lookup(registry, live) |> should.equal([#(live, entry)])
  set.to_list(entry.0)
  |> should.be_ok
  |> should.equal([#(#("o", "1"), "live-op")])
}

fn eviction_test_store_at(
  directory: String,
  max_open: String,
) -> #(document_store.DocumentStore, process.Pid, runtime.EtsTable) {
  let before = runtime.named_processes("floodgate_doc_store")
  setenv("FLOODGATE_DOC_IDLE_MS", "0")
  setenv("FLOODGATE_MAX_OPEN_DOCUMENTS", max_open)
  let documents = document_store.started(directory)
  setenv("FLOODGATE_DOC_IDLE_MS", "")
  setenv("FLOODGATE_MAX_OPEN_DOCUMENTS", "")
  let documents = documents |> should.be_ok
  let assert [owner] =
    runtime.named_processes("floodgate_doc_store")
    |> list.filter(fn(pid) { !list.contains(before, pid) })
  let assert [registry] = runtime.owned_tables([owner])
  process.unlink(owner)
  #(documents, owner, registry)
}

pub fn document_store_serializes_queued_writes_with_eviction_and_restart_test() -> Nil {
  let directory = unique_directory()
  let #(documents, owner, registry) = eviction_test_store_at(directory, "1")
  use <- exception.defer(fn() { stop_document_owner(owner, directory) })
  let first = store.topic("queued", "first")
  let second = store.topic("queued", "second")
  document_store.put_op(documents, first, 1, "before") |> should.equal(Ok(Nil))
  let assert [#(_, #(original, _))] = registry_lookup(registry, first)
  table_protected(original) |> should.be_true
  let name = document_store_name(owner) |> should.be_ok
  let subject = process.named_subject(name)
  let opened = process.new_subject()
  let written = process.new_subject()

  // Queue eviction first, then a public write to the warm document. A direct
  // write would acknowledge while the owner is suspended instead of queuing.
  let writer_ready = process.new_subject()
  let writer =
    process.spawn_unlinked(fn() {
      let release_writer = process.new_subject()
      process.send(writer_ready, release_writer)
      process.receive(release_writer, 5000) |> should.be_ok
      process.send(written, document_store.put_op(documents, first, 2, "after"))
    })
  use <- exception.defer(fn() { process.kill(writer) })
  let release_writer = process.receive(writer_ready, 5000) |> should.be_ok
  with_suspended_document_owner(owner, fn() {
    process.send(subject, document_store.Open(second, True, opened))
    process.send(release_writer, Nil)
    runtime.await(fn() { pending_put(owner) }, 100)
    process.receive(written, 0) |> should.equal(Error(Nil))
  })
  process.receive(opened, 5000) |> should.be_ok |> should.be_ok
  process.receive(written, 5000) |> should.be_ok |> should.equal(Ok(Nil))
  set.to_list(original) |> should.equal(Error(shelf.TableClosed))
  document_store.put_op(documents, second, 1, "evict-again")
  |> should.equal(Ok(Nil))
  sorted_document_ops(documents, first)
  |> should.equal(Ok([#(1, "before"), #(2, "after")]))

  stop_document_owner(owner, directory)
  let #(restarted, next_owner, _) = eviction_test_store_at(directory, "1")
  use <- exception.defer(fn() { stop_document_owner(next_owner, directory) })
  sorted_document_ops(restarted, first)
  |> should.equal(Ok([#(1, "before"), #(2, "after")]))
}

pub fn document_store_stale_registry_observations_cannot_replace_live_handles_test() -> Nil {
  let directory = unique_directory()
  let #(documents, owner, table) = eviction_test_store_at(directory, "1")
  use <- exception.defer(fn() { stop_document_owner(owner, directory) })
  let topic = store.topic("stale", "$1")
  let other = store.topic("stale", "other")
  document_store.put_op(documents, topic, 1, "saved") |> should.equal(Ok(Nil))
  let assert [#(_, stale)] = registry_lookup(table, topic)
  document_store.put_marker(documents, other) |> should.equal(Ok(Nil))
  document_store.get_ops(documents, topic) |> should.be_ok
  let assert [#(_, replacement)] = registry_lookup(table, topic)
  { stale.0 == replacement.0 } |> should.be_false
  let name = document_store_name(owner) |> should.be_ok
  let registry = document_registry.from_name(name)
  document_registry.touch(registry, topic, stale.0, -1)
  document_registry.delete_if(registry, topic, stale)
  document_registry.lookup(registry, topic) |> should.equal(Ok(replacement))

  registry_delete(table, topic) |> should.be_true
  document_registry.touch(registry, topic, stale.0, -1)
  document_registry.lookup(registry, topic) |> should.equal(Error(Nil))
  document_store.get_ops(documents, topic) |> should.equal(Ok([#(1, "saved")]))
  let assert [#(_, #(republished, _))] = registry_lookup(table, topic)
  republished |> should.equal(replacement.0)
  // One registry and one mirror, not a second mirror over the same file.
  runtime.owned_tables([owner]) |> list.length |> should.equal(2)
  document_registry.touch(registry, topic, republished, -1)
  document_registry.lookup(registry, topic)
  |> should.equal(Ok(#(republished, -1)))

  stop_document_owner(owner, directory)
  document_registry.insert(registry, topic, replacement) |> should.equal(Nil)
  document_registry.touch(registry, topic, republished, 0) |> should.equal(Nil)
  document_registry.delete_if(registry, topic, replacement) |> should.equal(Nil)
  document_registry.lookup(registry, topic) |> should.equal(Error(Nil))
  document_store.put_marker(documents, topic) |> should.equal(Error(Nil))
}

pub fn document_store_retains_failed_closes_for_retry_test() -> Nil {
  let directory = unique_directory()
  let #(documents, owner, registry) = eviction_test_store_at(directory, "1")
  use <- exception.defer(fn() { stop_document_owner(owner, directory) })
  let topic = store.topic("close", "retry")
  let other = store.topic("close", "other")
  document_store.put_op(documents, topic, 1, "acknowledged")
  |> should.equal(Ok(Nil))
  let assert [#(_, #(table, _))] = registry_lookup(registry, topic)
  let path =
    directory
    <> "/documents/t"
    <> { bit_array.from_string("close") |> bit_array.base16_encode }
    <> "/d"
    <> { bit_array.from_string("retry") |> bit_array.base16_encode }
    <> ".dets"
  with_blocked_snapshot(path, fn() {
    document_store.put_marker(documents, other) |> should.equal(Error(Nil))
    document_store.open_count(documents) |> should.equal(1)
    let assert [#(_, #(retained, _))] = registry_lookup(registry, topic)
    retained |> should.equal(table)
    document_store.put_op(documents, topic, 2, "still-writable")
    |> should.equal(Ok(Nil))
    let subject =
      document_store_name(owner) |> should.be_ok |> process.named_subject
    process.send(subject, document_store.Sweep)
    let reply = process.new_subject()
    process.send(subject, document_store.Open(topic, False, reply))
    process.receive(reply, 5000) |> should.be_ok |> should.equal(Ok(table))
  })
  // A later cap eviction retries the very same handle once persistence works.
  document_store.put_marker(documents, other) |> should.equal(Ok(Nil))
  set.to_list(table) |> should.equal(Error(shelf.TableClosed))
  document_store.open_count(documents) |> should.equal(1)
  sorted_document_ops(documents, topic)
  |> should.equal(Ok([#(1, "acknowledged"), #(2, "still-writable")]))
}

fn sorted_document_ops(
  documents: document_store.DocumentStore,
  topic: String,
) -> Result(List(#(Int, String)), Nil) {
  document_store.get_ops(documents, topic)
  |> result.map(fn(ops) { list.sort(ops, fn(a, b) { int.compare(a.0, b.0) }) })
}

pub fn document_store_timed_out_dispatch_is_not_replayed_test() -> Nil {
  let directory = unique_directory()
  let #(documents, owner, _) = eviction_test_store_at(directory, "1")
  use <- exception.defer(fn() { stop_document_owner(owner, directory) })
  let subject =
    document_store_name(owner) |> should.be_ok |> process.named_subject
  let topic = store.topic("timeout", "doc")
  let finished = process.new_subject()
  let ready = process.new_subject()
  let worker =
    process.spawn_unlinked(fn() {
      let release = process.new_subject()
      process.send(ready, release)
      process.receive(release, 5000) |> should.be_ok
      process.send(finished, document_store.put_op(documents, topic, 1, "once"))
    })
  use <- exception.defer(fn() { process.kill(worker) })
  let release = process.receive(ready, 5000) |> should.be_ok
  with_suspended_document_owner(owner, fn() {
    process.send(release, Nil)
    runtime.await(fn() { pending_put(owner) }, 100)
    process.receive(finished, 15_000)
    |> should.be_ok
    |> should.equal(Error(Nil))
    pending_put_count(owner) |> should.equal(1)
  })
  let barrier = process.new_subject()
  process.send(subject, document_store.Open(topic, False, barrier))
  process.receive(barrier, 5000) |> should.be_ok |> should.be_ok
  document_store.get_ops(documents, topic) |> should.equal(Ok([#(1, "once")]))
}

pub fn document_store_distinguishes_live_and_torn_down_close_failures_test() -> Nil {
  let directory = unique_directory()
  ensure_directory(directory) |> should.equal(Ok(Nil))
  let table =
    open_table(
      directory,
      "floodgate_close_status",
      "close.dets",
      string_pair_key(),
    )
  let failure = Error(shelf.FileError("close failed"))
  document_store.close_status(table, failure)
  |> should.equal(#(False, failure))
  set.close(table) |> should.equal(Ok(Nil))
  // Model Shelf's finalization: the error is returned after ETS is deleted.
  document_store.close_status(table, failure)
  |> should.equal(#(True, failure))
}

fn with_suspended_document_owner(owner: process.Pid, run: fn() -> a) -> a {
  runtime.suspend(owner) |> should.be_true
  use <- exception.defer(fn() { runtime.resume(owner) |> should.be_true })
  run()
}

fn with_blocked_snapshot(path: String, run: fn() -> a) -> a {
  block_snapshot(path)
  use <- exception.defer(fn() { unblock_snapshot(path) })
  run()
}

fn stop_document_owner(owner: process.Pid, directory: String) -> Nil {
  let files = document_file_processes(directory)
  let monitor = process.monitor(owner)
  process.kill(owner)
  await_document_process_exit(monitor)
  list.each(files, fn(file) {
    process.monitor(file) |> await_document_process_exit
  })
  runtime.await(fn() { shared.files_closed(directory) }, 500)
}

fn await_document_process_exit(monitor: process.Monitor) -> Nil {
  use <- exception.defer(fn() { process.demonitor_process(monitor) })
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(5000)
  |> should.be_ok
}

@external(erlang, "document_store_test_support_ffi", "protected")
fn table_protected(table: document_store.Table) -> Bool

@external(erlang, "document_store_test_support_ffi", "pending_put")
fn pending_put(owner: process.Pid) -> Bool

@external(erlang, "document_store_test_support_ffi", "pending_put_count")
fn pending_put_count(owner: process.Pid) -> Int

@external(erlang, "document_store_test_support_ffi", "block_snapshot")
fn block_snapshot(path: String) -> Nil

@external(erlang, "document_store_test_support_ffi", "unblock_snapshot")
fn unblock_snapshot(path: String) -> Nil

@external(erlang, "shared_store_test_support_ffi", "file_processes")
fn document_file_processes(directory: String) -> List(process.Pid)

@external(erlang, "ets", "lookup")
fn registry_lookup(
  registry: runtime.EtsTable,
  topic: String,
) -> List(#(String, document_store.Entry))

@external(erlang, "ets", "insert")
fn registry_insert(
  registry: runtime.EtsTable,
  row: #(String, document_store.Entry),
) -> Bool

@external(erlang, "ets", "delete")
fn registry_delete(registry: runtime.EtsTable, topic: String) -> Bool

@external(erlang, "runtime_test_support_ffi", "registered_name")
fn document_store_name(
  owner: process.Pid,
) -> Result(process.Name(document_store.Message), Nil)

@external(erlang, "floodgate_ffi", "setenv")
fn setenv(name: String, value: String) -> Nil

pub fn unavailable_backend_is_not_an_absent_document_or_tenant_test() -> Nil {
  let backend = memory_store.from_name(memory_store.new_name())
  let topic = store.topic("unavailable", "document")
  store.open(backend) |> should.equal(Error(Nil))
  store.has_document(backend, topic) |> should.equal(Error(Nil))
  store.get_ops(backend, topic) |> should.equal(Error(Nil))
  store.get_summary(backend, topic)
  |> should.equal(Error(store.Unavailable))
  store.get_object(backend, topic, "object")
  |> should.equal(Error(store.Unavailable))
  store.get_ref(backend, "unavailable", "refs/heads/document")
  |> should.equal(Error(store.Unavailable))
  store.list_refs(backend, "unavailable") |> should.equal(Error(Nil))
  store.create_tenant(backend, "unavailable") |> should.equal(Error(Nil))
  store.get_tenant(backend, "unavailable")
  |> should.equal(Error(store.Unavailable))
  store.register_tenant(backend, "unavailable", "secret")
  |> should.equal(Error(Nil))
  store.unregister_tenant(backend, "unavailable") |> should.equal(Error(Nil))
  store.tenant_exists(backend, "unavailable") |> should.equal(Error(Nil))
  store.list_tenants(backend) |> should.equal(Error(Nil))
  store.ensure_startup_tenant(backend, "unavailable", "secret")
  |> should.equal(Error(Nil))
  store.admin_user_count(backend) |> should.equal(Error(Nil))
  store.get_admin_user(backend, "unavailable")
  |> should.equal(Error(store.Unavailable))
  store.get_admin_session(backend, "unavailable")
  |> should.equal(Error(store.Unavailable))
  store.delete_admin_session(backend, "unavailable")
  |> should.equal(Error(Nil))
  let assert Error(_) = session.start_with_backend(backend)
  Nil
}

pub fn recursive_git_tree_response_preserves_child_paths_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let topic = "document:t:recursive"
  let child =
    "{\"tree\":[{\"path\":\"leaf\",\"mode\":\"100644\",\"type\":\"blob\",\"sha\":\"blob\"}]}"
  let child_sha = git.create(backend, topic, "trees", child) |> should.be_ok
  let body =
    "{\"tree\":[{\"path\":\"folder\",\"mode\":\"040000\",\"type\":\"tree\",\"sha\":\""
    <> child_sha
    <> "\"}]}"
  let response =
    git.object_response(
      backend,
      "http://localhost",
      "t",
      topic,
      "trees",
      "root",
      body,
      True,
    )
    |> should.be_ok
    |> json.to_string
  response |> string.contains("\"path\":\"folder\"") |> should.be_true
  response
  |> string.contains("\"path\":\"folder/leaf\"")
  |> should.be_true
}

pub fn git_storage_failures_do_not_return_partial_success_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let unavailable =
    store.Backend(
      ..backend,
      get_object: fn(_, _) { Error(store.Unavailable) },
      put_object: fn(_, _, _) { Error(Nil) },
    )
  git.create(
    unavailable,
    "document:t:git-failure",
    "blobs",
    "{\"content\":\"\"}",
  )
  |> should.equal(Error(git.ObjectStorageUnavailable))
  git.create(unavailable, "document:t:git-failure", "unknown", "{}")
  |> should.equal(Error(git.InvalidObject))

  let body =
    "{\"tree\":[{\"path\":\"child\",\"mode\":\"040000\",\"type\":\"tree\",\"sha\":\"child\"}]}"
  let assert Error(git.ObjectStorageUnavailable) =
    git.object_response(
      unavailable,
      "http://localhost",
      "t",
      "document:t:git-failure",
      "trees",
      "root",
      body,
      True,
    )
  let assert Error(git.StorageUnavailable) =
    git.commit_history_response(
      unavailable,
      "http://localhost",
      "t",
      "document:t:git-failure",
      "commit",
      1,
    )
  Nil
}

pub fn runtime_supervisor_stops_children_when_its_caller_exits_test() -> Nil {
  let ready = process.new_subject()
  let worker_ready = process.new_subject()
  let _parent =
    process.spawn_unlinked(fn() {
      let stop = process.new_subject()
      let started =
        static_supervisor.new(static_supervisor.OneForOne)
        |> static_supervisor.add(
          supervision.worker(fn() {
            let worker =
              actor.new(Nil)
              |> actor.on_message(fn(_, _message: Nil) { actor.continue(Nil) })
              |> actor.start
              |> should.be_ok
            process.send(worker_ready, worker.pid)
            Ok(worker)
          }),
        )
        |> store.start_supervisor
        |> should.be_ok
      process.send(ready, #(started.pid, stop))
      process.receive_forever(stop)
    })
  let #(owner, stop) = process.receive(ready, 1000) |> should.be_ok
  let worker = process.receive(worker_ready, 1000) |> should.be_ok
  let owner_monitor = process.monitor(owner)
  let worker_monitor = process.monitor(worker)
  process.send(stop, Nil)
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(owner_monitor, fn(down) { down })
    |> process.selector_receive(1000)
  let assert Ok(process.ProcessDown(_, _, _)) =
    process.new_selector()
    |> process.select_specific_monitor(worker_monitor, fn(down) { down })
    |> process.selector_receive(1000)
  process.is_alive(owner) |> should.be_false
  process.is_alive(worker) |> should.be_false
}

pub fn owned_shutdown_waits_for_the_child_down_before_owner_exit_test() -> Nil {
  let ready = process.new_subject()
  let shutting_down = process.new_subject()
  let _parent =
    process.spawn_unlinked(fn() {
      let stop = process.new_subject()
      let owned =
        store.start_owned(fn() {
          actor.new_with_initialiser(1000, fn(self) {
            process.trap_exits(True)
            Ok(
              actor.initialised(Nil)
              |> actor.selecting(
                process.new_selector()
                |> process.select_trapped_exits(fn(exit) { exit }),
              )
              |> actor.returning(self),
            )
          })
          |> actor.on_message(fn(_, _exit) {
            let release = process.new_subject()
            process.send(shutting_down, release)
            process.receive_forever(release)
            actor.stop()
          })
          |> actor.start
        })
        |> should.be_ok
      process.send(ready, #(owned.pid, stop))
      process.receive_forever(stop)
    })
  let #(owner, stop) = process.receive(ready, 1000) |> should.be_ok
  let monitor = process.monitor(owner)
  process.send(stop, Nil)
  let release = process.receive(shutting_down, 1000) |> should.be_ok
  process.is_alive(owner) |> should.be_true
  process.send(release, Nil)
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)
}

pub fn eager_shelf_owners_and_resources_follow_embedding_lifetime_test() -> Nil {
  let before = runtime.processes()
  let files_before = runtime.dets_tables()
  let ready = process.new_subject()
  // Five shared tables (refs, ref index, tenants, admin users, admin
  // sessions) plus the one document file.
  let embedding =
    process.spawn_unlinked(fn() {
      let backend = shelf_store.new(unique_directory()) |> should.be_ok
      store.put_op(backend, store.topic("lifetime", "document"), 1, "body")
      |> should.be_ok
      let owners =
        list.append(
          runtime.named_processes("floodgate_shelf_store"),
          runtime.named_processes("floodgate_doc_store"),
        )
        |> list.filter(fn(pid) { !list.contains(before, pid) })
      let files =
        runtime.dets_tables()
        |> list.filter(fn(name) { !list.contains(files_before, name) })
      runtime.await(fn() { list.length(runtime.guardians(owners)) == 6 }, 100)
      let stop = process.new_subject()
      process.send(ready, #(
        owners,
        runtime.owned_tables(owners),
        files,
        runtime.guardians(owners),
        stop,
      ))
      process.receive_forever(stop)
    })
  let #(owners, tables, files, guardians, stop) =
    process.receive(ready, 5000) |> should.be_ok
  list.length(owners) |> should.equal(2)
  { list.length(tables) >= 6 } |> should.be_true
  list.length(files) |> should.equal(6)
  list.length(guardians) |> should.equal(6)
  let monitor = process.monitor(embedding)
  process.send(stop, Nil)
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)
  runtime.await(
    fn() {
      list.all(owners, fn(pid) { !process.is_alive(pid) })
      && list.all(guardians, fn(pid) { !process.is_alive(pid) })
      && list.all(tables, fn(table) { !runtime.table_alive(table) })
      && list.all(files, fn(name) { !runtime.file_alive(name) })
    },
    300,
  )
}

pub fn runtime_storage_initialization_failure_returns_error_test() -> Nil {
  let assert Error(_) =
    floodgate.start_with_backend(
      "startup-failure",
      "secret",
      shelf_store.supervised("/dev/null/floodgate"),
    )
  Nil
}

pub fn storage_startup_failures_return_errors_test() -> Nil {
  // A file cannot serve as the parent directory on any supported OTP target.
  let assert Error(_) = shelf_store.new("/dev/null/floodgate")
  let assert Error(_) = document_store.started("/dev/null/floodgate")
  Nil
}

pub fn corrupt_cold_document_returns_error_and_service_unavailable_test() -> Nil {
  list.each([#("s", ""), #("o", "invalid-sequence")], fn(key) {
    let directory = unique_directory()
    setenv("FLOODGATE_MAX_OPEN_DOCUMENTS", "1")
    let backend_result = shelf_store.new(directory)
    setenv("FLOODGATE_MAX_OPEN_DOCUMENTS", "")
    let backend = backend_result |> should.be_ok
    let tenant = "corrupt-cold"
    let document_id = "document"
    let topic = store.topic(tenant, document_id)
    let assert Ok(Nil) = store.put_document(backend, topic)
    // The one-file limit closes the document before its persisted data is
    // changed, so the subsequent read must recover from disk, not a cache.
    let assert Ok(Nil) =
      store.put_document(backend, store.topic(tenant, "evict"))
    let path =
      "documents/t"
      <> { bit_array.from_string(tenant) |> bit_array.base16_encode }
      <> "/d"
      <> { bit_array.from_string(document_id) |> bit_array.base16_encode }
      <> ".dets"
    let table =
      open_table(directory, "corrupt_document", path, string_pair_key())
    let assert Ok(Nil) = set.insert(into: table, key: key, value: "invalid")
    let assert Ok(Nil) = set.close(table)

    let assert Error(_) = document_state.rehydrate(backend, topic)
    let document_session = session.start_with_backend(backend) |> should.be_ok
    session.sequence_number(document_session, topic)
    |> should.equal(Error(Nil))
    floodgate.document_response(document_session, tenant, document_id).status
    |> should.equal(503)
    session.cached_documents(document_session) |> should.equal(0)
  })
}

fn open_table(
  directory: String,
  name: String,
  path: String,
  key: decode.Decoder(k),
) -> set.PSet(k, String) {
  let config =
    shelf.config(name: name, path: path, base_directory: directory)
    |> shelf.write_mode(mode: shelf.WriteThrough)
  let assert Ok(table) =
    set.open_config(config: config, key: key, value: decode.string)
  table
}

fn open_bag_table(
  directory: String,
  name: String,
  path: String,
  key: decode.Decoder(k),
  value: decode.Decoder(v),
) -> bag.PBag(k, v) {
  let config =
    shelf.config(name: name, path: path, base_directory: directory)
    |> shelf.write_mode(mode: shelf.WriteThrough)
  let assert Ok(table) = bag.open_config(config: config, key: key, value: value)
  table
}

fn string_pair_key() -> decode.Decoder(#(String, String)) {
  use a <- decode.field(0, decode.string)
  use b <- decode.field(1, decode.string)
  decode.success(#(a, b))
}

@external(erlang, "floodgate_shelf_ffi", "ensure_dir")
fn ensure_directory(directory: String) -> Result(Nil, String)

pub fn backend_substitution_preserves_runtime_session_and_historian_observations_test() -> Nil {
  let memory_observation =
    observe_runtime_contract({ memory_store.new() |> should.be_ok })
  let shelf_observation =
    observe_runtime_contract({
      shelf_store.new(unique_directory()) |> should.be_ok
    })

  shelf_observation |> should.equal(memory_observation)
}

fn assert_backend_contract(
  backend: store.Backend,
  topic: String,
  tenant: String,
) -> Nil {
  { store.open(backend) |> should.be_ok }

  { store.has_document(backend, topic) |> should.be_ok } |> should.be_false
  let assert Ok(Nil) = store.put_document(backend, topic)
  { store.has_document(backend, topic) |> should.be_ok } |> should.be_true

  let assert Ok(Nil) = store.put_op(backend, topic, 2, "second")
  let assert Ok(Nil) = store.put_op(backend, topic, 1, "first")
  { store.get_ops(backend, topic) |> should.be_ok }
  |> should.equal([#(1, "first"), #(2, "second")])

  // Re-putting a sequence number replaces it rather than accumulating. The
  // shelf backend indexes ops by topic to avoid scanning the whole table, so
  // this is what pins the index to the set it indexes.
  let assert Ok(Nil) = store.put_op(backend, topic, 2, "second-replaced")
  { store.get_ops(backend, topic) |> should.be_ok }
  |> should.equal([#(1, "first"), #(2, "second-replaced")])

  // And one document's ops never surface in another's.
  let other = topic <> "-other"
  let assert Ok(Nil) = store.put_op(backend, other, 1, "other-first")
  { store.get_ops(backend, other) |> should.be_ok }
  |> should.equal([#(1, "other-first")])
  { store.get_ops(backend, topic) |> should.be_ok }
  |> should.equal([#(1, "first"), #(2, "second-replaced")])

  store.get_summary(backend, topic) |> should.equal(Error(store.NotFound))
  let assert Ok(Nil) = store.put_summary(backend, topic, "summary-sha", 2)
  store.get_summary(backend, topic) |> should.equal(Ok(#("summary-sha", 2)))

  // Objects are keyed by topic, not tenant, so they land in the document's own
  // storage and another document in the same tenant cannot see them.
  store.get_object(backend, topic, "missing")
  |> should.equal(Error(store.NotFound))
  let assert Ok(Nil) =
    store.put_object(backend, topic, "object-sha", "object-body")
  store.get_object(backend, topic, "object-sha")
  |> should.equal(Ok("object-body"))
  store.get_object(backend, topic <> "-other", "object-sha")
  |> should.equal(Error(store.NotFound))

  store.create_ref(backend, tenant, "refs/heads/z", "z-sha")
  |> should.equal(Ok(True))
  store.create_ref(backend, tenant, "refs/heads/z", "replacement")
  |> should.equal(Ok(False))
  let assert Ok(Nil) = store.put_ref(backend, tenant, "refs/heads/a", "a-sha")
  store.get_ref(backend, tenant, "refs/heads/z")
  |> should.equal(Ok("z-sha"))
  { store.list_refs(backend, tenant) |> should.be_ok }
  |> should.equal([
    #("refs/heads/a", "a-sha"),
    #("refs/heads/z", "z-sha"),
  ])

  // Refs are indexed by tenant for the same reason ops are by topic: a losing
  // `create_ref` must leave no index entry, an overwrite must not duplicate one,
  // and another tenant's refs must not appear here.
  let assert Ok(Nil) = store.put_ref(backend, tenant, "refs/heads/a", "a-sha-2")
  let assert Ok(Nil) =
    store.put_ref(backend, tenant <> "-other", "refs/heads/elsewhere", "e-sha")
  { store.list_refs(backend, tenant) |> should.be_ok }
  |> should.equal([
    #("refs/heads/a", "a-sha-2"),
    #("refs/heads/z", "z-sha"),
  ])
}

// This exercises runtime composition, session output, and Historian JSON
// directly. HTTP and Socket.IO traversal is covered by the live suite.
fn observe_runtime_contract(backend: store.Backend) -> RuntimeObservation {
  let topic = "document:backend-runtime:document"
  let tenant = "backend-runtime"
  let assert Ok(#(_channels, document_session)) =
    floodgate.start_with_backend(tenant, "backend-runtime-secret", backend)
  {
    session.create_initialized(document_session, topic, fn() {
      Ok(Some(#("summary-7", 7)))
    })
    |> should.be_ok
  }

  let session.Connected(
    existing,
    roster,
    initial_ops,
    summary_handle,
    summary_sequence_number,
    current_sequence_number,
    _recovery,
    _membership,
  ) = {
    session.connect(
      document_session,
      topic,
      "socket-client",
      session.Write,
      "{\"mode\":\"write\"}",
      "{\"clientId\":\"socket-client\"}",
      1_700_000_000,
    )
    |> should.be_ok
  }

  let assert session.MessageAssigned(_, _, _) = {
    session.submit_message(
      document_session,
      topic,
      "socket-client",
      1,
      current_sequence_number,
      fn(sequence_number, minimum_sequence_number) {
        json.object([
          #("sequenceNumber", json.int(sequence_number)),
          #("minimumSequenceNumber", json.int(minimum_sequence_number)),
          #("type", json.string("op")),
          #("contents", json.string("runtime-body")),
        ])
        |> json.to_string
      },
    )
    |> should.be_ok
  }

  let deltas_json =
    { session.since(document_session, topic, 7) |> should.be_ok }
    |> list.map(session.stored_message_to_json)
    |> json.preprocessed_array
    |> json.to_string

  let blob_body = "{\"content\":\"d2lyZQ==\",\"encoding\":\"base64\"}"
  let assert Ok(blob_sha) = git.create(backend, topic, "blobs", blob_body)
  let assert Ok(blob_json) =
    git.object_response(
      backend,
      "http://floodgate.test",
      tenant,
      topic,
      "blobs",
      blob_sha,
      blob_body,
      False,
    )
  let assert Ok(Nil) =
    git.put_ref(backend, tenant, "refs/heads/document", blob_sha)
  let refs_json =
    { git.list_refs(backend, tenant) |> should.be_ok }
    |> list.map(fn(ref) {
      git.ref_response("http://floodgate.test", tenant, ref.0, ref.1)
    })
    |> json.preprocessed_array
    |> json.to_string

  RuntimeObservation(
    existing,
    roster,
    initial_ops,
    #(summary_handle, summary_sequence_number),
    current_sequence_number,
    deltas_json,
    json.to_string(blob_json),
    refs_json,
  )
}
