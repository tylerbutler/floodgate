import floodgate/git
import floodgate/initial_summary
import floodgate/memory_store
import floodgate/session
import floodgate/store
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleeunit/should
import runtime_test_support as runtime

type BlockedRead =
  process.Subject(#(process.Pid, process.Subject(Nil)))

pub fn existence_read_errors_reply_without_crashing_or_replaying_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let reads = process.new_subject()
  let writes = process.new_subject()
  let unavailable =
    store.Backend(
      ..backend,
      has_document: fn(_) {
        block_read(reads)
        Error(Nil)
      },
      put_document: fn(_) {
        process.send(writes, Nil)
        Ok(Nil)
      },
    )
  let document_session = session.start_with_backend(unavailable) |> should.be_ok
  let topic = store.topic("read-errors", "existence")
  let operations = [
    fn() { session.create(document_session, topic) |> should.equal(Error(Nil)) },
    fn() {
      session.join(document_session, topic, "writer")
      |> should.equal(Error(Nil))
    },
    fn() {
      session.join_presence(document_session, topic, "reader", session.Read)
      |> should.equal(Error(Nil))
    },
    fn() {
      session.join_sequenced(document_session, topic, "writer", "{}", 1)
      |> should.equal(Error(Nil))
    },
    fn() {
      session.connect(
        document_session,
        topic,
        "writer",
        session.Write,
        "{}",
        "{}",
        1,
      )
      |> should.equal(Error(Nil))
    },
    fn() {
      session.create_initialized(document_session, topic, fn() {
        process.send(writes, Nil)
        Ok(None)
      })
      |> should.equal(Error(Nil))
    },
    fn() {
      session.write_ref(
        document_session,
        "read-errors",
        "other",
        "heads/existence",
        "sha",
        True,
      )
      |> should.equal(session.RefUnavailable)
    },
  ]
  list.each(operations, fn(operation) {
    assert_normal_empty_exit(reads, document_session, operation)
  })
  process.receive(writes, 0) |> should.equal(Error(Nil))
}

pub fn recovery_read_errors_reply_without_crashing_or_mutating_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let reads = process.new_subject()
  let writes = process.new_subject()
  let unavailable =
    store.Backend(
      ..backend,
      has_document: fn(_) { Ok(True) },
      get_ops: fn(_) {
        block_read(reads)
        Error(Nil)
      },
      put_document: fn(_) {
        process.send(writes, Nil)
        Ok(Nil)
      },
    )
  let document_session = session.start_with_backend(unavailable) |> should.be_ok
  let topic = store.topic("read-errors", "recovery")
  list.each(
    [
      fn() {
        session.create(document_session, topic) |> should.equal(Error(Nil))
      },
      fn() {
        session.connect(
          document_session,
          topic,
          "writer",
          session.Write,
          "{}",
          "{}",
          1,
        )
        |> should.equal(Error(Nil))
      },
      fn() {
        session.submit(document_session, topic, "writer", 1, 0, "{}")
        |> should.equal(Error(Nil))
      },
      fn() {
        session.initialize_summary(document_session, topic, "sha", 0)
        |> should.equal(Error(Nil))
      },
      fn() {
        session.published_summary(document_session, topic)
        |> should.equal(Error(git.StorageUnavailable))
      },
    ],
    fn(operation) {
      assert_normal_empty_exit(reads, document_session, operation)
    },
  )
  process.receive(writes, 0) |> should.equal(Error(Nil))
}

pub fn membership_read_failure_preserves_the_cached_actor_and_roster_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let topic = store.topic("read-errors", "membership")
  // Fail only after creation, so Connect reaches membership reconciliation
  // with a cached document rather than failing during recovery.
  let controlled =
    store.Backend(..backend, get_ops: fn(topic) {
      use exists <- result.try(backend.has_document(topic))
      case exists {
        True -> Error(Nil)
        False -> Ok([])
      }
    })
  let document_session = session.start_with_backend(controlled) |> should.be_ok
  session.create_initialized(document_session, topic, fn() { Ok(None) })
  |> should.equal(Ok(session.Created))
  let owner = session.document_owner(document_session, topic) |> should.be_ok
  session.connect(
    document_session,
    topic,
    "writer",
    session.Write,
    "{}",
    "{}",
    1,
  )
  |> should.equal(Error(Nil))
  session.document_owner(document_session, topic) |> should.equal(Ok(owner))
  process.is_alive(owner) |> should.be_true
  session.roster(document_session, topic) |> should.equal([])
  backend.get_ops(topic) |> should.equal(Ok([]))
  session.sequence_number(document_session, topic) |> should.equal(Ok(0))
}

pub fn publication_existence_failure_after_recovery_is_not_a_success_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let reads = process.new_subject()
  let controlled =
    store.Backend(..backend, has_document: fn(_) {
      let reply = process.new_subject()
      process.send(reads, #(process.self(), reply))
      process.receive(reply, 1000) |> should.be_ok
    })
  let document_session = session.start_with_backend(controlled) |> should.be_ok
  let topic = store.topic("read-errors", "published")
  let finished = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      process.send(finished, session.published_summary(document_session, topic))
    })
  let #(preflight, proceed) = process.receive(reads, 1000) |> should.be_ok
  preflight |> should.equal(caller)
  process.send(proceed, Ok(True))
  let #(owner, fail) = process.receive(reads, 1000) |> should.be_ok
  let monitor = process.monitor(owner)
  process.send(fail, Error(Nil))
  process.receive(finished, 1000)
  |> should.equal(Ok(Error(git.StorageUnavailable)))
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)
  runtime.await(fn() { session.cached_documents(document_session) == 0 }, 100)
}

pub fn failed_initialization_and_missing_heads_stop_with_eviction_disabled_test() -> Nil {
  use <- runtime.with_environment("FLOODGATE_DOC_IDLE_MS", Some("0"))
  let backend = memory_store.new() |> should.be_ok
  let document_session = session.start_with_backend(backend) |> should.be_ok
  let topic = store.topic("empty-actors", "document")
  session.create_initialized(document_session, topic, fn() {
    Error(initial_summary.StorageUnavailable)
  })
  |> should.equal(Error(Nil))
  runtime.await(fn() { session.cached_documents(document_session) == 0 }, 100)
  session.create_initialized(document_session, topic, fn() {
    Error(initial_summary.InvalidSummary)
  })
  |> should.equal(Ok(session.InvalidInitialSummary))
  runtime.await(fn() { session.cached_documents(document_session) == 0 }, 100)
  session.write_ref(
    document_session,
    "empty-actors",
    "other",
    "heads/document",
    "sha",
    True,
  )
  |> should.equal(session.RefWritten)
  runtime.await(fn() { session.cached_documents(document_session) == 0 }, 100)
  backend.has_document(topic) |> should.equal(Ok(False))
  backend.get_ref("empty-actors", "refs/heads/document")
  |> should.equal(Ok("sha"))
}

fn block_read(reads: BlockedRead) -> Nil {
  let release = process.new_subject()
  process.send(reads, #(process.self(), release))
  process.receive(release, 1000) |> should.equal(Ok(Nil))
}

fn assert_normal_empty_exit(
  reads: BlockedRead,
  document_session: session.Session,
  operation: fn() -> Nil,
) -> Nil {
  let finished = process.new_subject()
  let _caller =
    process.spawn_unlinked(fn() {
      operation()
      process.send(finished, Nil)
    })
  let #(owner, release) = process.receive(reads, 1000) |> should.be_ok
  let monitor = process.monitor(owner)
  process.send(release, Nil)
  process.receive(finished, 1000) |> should.equal(Ok(Nil))
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)
  runtime.await(fn() { session.cached_documents(document_session) == 0 }, 100)
  process.receive(reads, 0) |> should.equal(Error(Nil))
}
