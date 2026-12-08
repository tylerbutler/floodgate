import exception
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
  session.roster(document_session, topic) |> should.equal(Ok([]))
  backend.get_ops(topic) |> should.equal(Ok([]))
  session.sequence_number(document_session, topic) |> should.equal(Ok(0))
}

pub fn roster_reads_return_errors_when_the_busy_document_dies_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let reads = process.new_subject()
  let controlled =
    store.Backend(..backend, has_document: fn(_) {
      block_read(reads)
      Ok(False)
    })
  let document_session = session.start_with_backend(controlled) |> should.be_ok
  let topic = store.topic("lifecycle", "busy-roster")
  let created = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      process.send(
        created,
        session.create_initialized(document_session, topic, fn() { Ok(None) }),
      )
    })
  let #(document_pid, _) = process.receive(reads, 1000) |> should.be_ok
  let clients = process.new_subject()
  let roster = process.new_subject()
  let _ =
    process.spawn_unlinked(fn() {
      process.send(clients, session.clients(document_session, topic))
    })
  let _ =
    process.spawn_unlinked(fn() {
      process.send(roster, session.roster(document_session, topic))
    })
  runtime.await(fn() { runtime.message_count_for(document_pid) == Ok(2) }, 100)
  process.kill(document_pid)
  process.receive(clients, 1000) |> should.equal(Ok(Error(Nil)))
  process.receive(roster, 1000) |> should.equal(Ok(Error(Nil)))
  process.receive(created, 1000) |> should.equal(Ok(Error(Nil)))
}

pub fn factory_death_restarts_registry_and_document_actors_together_test() -> Nil {
  let factories = runtime.named_processes("floodgate_documents")
  let document_session = session.start() |> should.be_ok
  let assert [factory] =
    runtime.named_processes("floodgate_documents")
    |> list.filter(fn(pid) { !list.contains(factories, pid) })
  let topic = store.topic("lifecycle", "factory-restart")
  session.join(document_session, topic, "writer") |> should.be_ok
  let document_pid =
    session.document_owner(document_session, topic) |> should.be_ok
  let owner = session.owner(document_session) |> should.be_ok
  process.kill(factory)
  runtime.await(
    fn() {
      case session.owner(document_session) {
        Ok(restarted) -> restarted != owner && !process.is_alive(document_pid)
        Error(Nil) -> False
      }
    },
    100,
  )
  session.clients(document_session, topic) |> should.equal(Ok([]))
  session.join(document_session, topic, "after-restart") |> should.be_ok
  session.clients(document_session, topic)
  |> should.equal(Ok(["after-restart"]))
}

pub fn owned_reader_death_removes_roster_without_a_durable_leave_test() -> Nil {
  let document_session = session.start() |> should.be_ok
  let topic = store.topic("lifecycle", "reader-death")
  let ready = process.new_subject()
  let departed = process.new_subject()
  let reader =
    process.spawn_unlinked(fn() {
      session.connect_owned(
        document_session,
        topic,
        "reader",
        session.Read,
        "{}",
        "{}",
        1,
        fn() { Nil },
        fn(op) { process.send(departed, op) },
      )
      |> should.be_ok
      process.send(ready, Nil)
      process.receive_forever(process.new_subject())
    })
  process.receive(ready, 1000) |> should.be_ok
  process.kill(reader)
  process.receive(departed, 1000) |> should.equal(Ok(None))
  session.clients(document_session, topic) |> should.equal(Ok([]))
  session.since(document_session, topic, 0) |> should.equal(Ok([]))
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

pub fn queued_duplicate_creates_finish_before_empty_actor_retires_test() -> Nil {
  use <- runtime.with_environment("FLOODGATE_DOC_IDLE_MS", Some("0"))
  let backend = memory_store.new() |> should.be_ok
  let topic = store.topic("queued-retirement", "existing")
  backend.put_document(topic) |> should.equal(Ok(Nil))
  let reads = process.new_subject()
  let controlled =
    store.Backend(..backend, has_document: fn(topic) {
      block_read(reads)
      backend.has_document(topic)
    })
  let document_session = session.start_with_backend(controlled) |> should.be_ok
  let finished = process.new_subject()
  let create = fn() {
    process.send(
      finished,
      session.create_initialized(document_session, topic, fn() {
        panic as "An existing document must not be rebuilt"
      }),
    )
  }
  let _first = process.spawn_unlinked(create)
  let #(owner, release) = process.receive(reads, 1000) |> should.be_ok
  let _second = process.spawn_unlinked(create)
  runtime.await(fn() { runtime.message_count_for(owner) == Ok(1) }, 100)
  process.send(release, Nil)
  let #(same_owner, release) = process.receive(reads, 1000) |> should.be_ok
  same_owner |> should.equal(owner)
  let _third = process.spawn_unlinked(create)
  runtime.await(fn() { runtime.message_count_for(owner) == Ok(2) }, 100)
  process.send(release, Nil)
  let #(same_owner, release) = process.receive(reads, 1000) |> should.be_ok
  same_owner |> should.equal(owner)
  process.send(release, Nil)
  process.receive(finished, 1000) |> should.equal(Ok(Ok(session.AlreadyExists)))
  process.receive(finished, 1000) |> should.equal(Ok(Ok(session.AlreadyExists)))
  process.receive(finished, 1000) |> should.equal(Ok(Ok(session.AlreadyExists)))
  runtime.await(fn() { session.cached_documents(document_session) == 0 }, 100)
}

pub fn queued_valid_create_runs_once_after_invalid_create_test() -> Nil {
  list.each([#("0", 0), #("100", 1)], fn(configuration) {
    use <- runtime.with_environment(
      "FLOODGATE_DOC_IDLE_MS",
      Some(configuration.0),
    )
    queued_valid_create(configuration.1)
  })
}

pub fn idle_sweep_before_admission_recovers_reads_and_create_test() -> Nil {
  use <- runtime.with_environment("FLOODGATE_DOC_IDLE_MS", Some("20"))
  list.each(["exists", "sequence", "create"], swept_request)
}

fn swept_request(kind: String) -> Nil {
  let document_session = session.start() |> should.be_ok
  let topic = store.topic("admission", "swept")
  session.create(document_session, topic) |> should.equal(Ok(False))
  let owner = session.document_owner(document_session, topic) |> should.be_ok
  runtime.suspend(owner) |> should.be_true
  let finished = process.new_subject()
  {
    use <- exception.defer(fn() { runtime.resume(owner) })
    process.sleep(40)
    let _caller =
      process.spawn_unlinked(fn() {
        case kind {
          "exists" ->
            session.exists(document_session, topic) |> should.equal(Ok(True))
          "sequence" ->
            session.sequence_number(document_session, topic)
            |> should.equal(Ok(0))
          _ ->
            session.create_initialized(document_session, topic, fn() {
              panic as "An existing document must not be rebuilt"
            })
            |> should.equal(Ok(session.AlreadyExists))
        }
        process.send(finished, Nil)
      })
    runtime.await(fn() { runtime.message_count_for(owner) == Ok(2) }, 100)
  }
  process.receive(finished, 1000) |> should.equal(Ok(Nil))
  runtime.await(fn() { session.cached_documents(document_session) == 0 }, 100)
  session.exists(document_session, topic) |> should.equal(Ok(True))
  session.sequence_number(document_session, topic) |> should.equal(Ok(0))
}

fn queued_valid_create(queued_sweeps: Int) -> Nil {
  let document_session = session.start() |> should.be_ok
  let topic = store.topic("queued-retirement", "new")
  let entered = process.new_subject()
  let first_finished = process.new_subject()
  let _first =
    process.spawn_unlinked(fn() {
      process.send(
        first_finished,
        session.create_initialized(document_session, topic, fn() {
          block_read(entered)
          Error(initial_summary.InvalidSummary)
        }),
      )
    })
  let #(owner, release) = process.receive(entered, 1000) |> should.be_ok
  runtime.await(
    fn() { runtime.message_count_for(owner) == Ok(queued_sweeps) },
    100,
  )
  let second_finished = process.new_subject()
  let builds = process.new_subject()
  let _second =
    process.spawn_unlinked(fn() {
      process.send(
        second_finished,
        session.create_initialized(document_session, topic, fn() {
          process.send(builds, Nil)
          Ok(None)
        }),
      )
    })
  runtime.await(
    fn() { runtime.message_count_for(owner) == Ok(queued_sweeps + 1) },
    100,
  )
  process.send(release, Nil)
  process.receive(first_finished, 1000)
  |> should.equal(Ok(Ok(session.InvalidInitialSummary)))
  process.receive(second_finished, 1000)
  |> should.equal(Ok(Ok(session.Created)))
  process.receive(builds, 1000) |> should.equal(Ok(Nil))
  process.receive(builds, 0) |> should.equal(Error(Nil))
  session.document_owner(document_session, topic) |> should.equal(Ok(owner))
  session.exists(document_session, topic) |> should.equal(Ok(True))
}

pub fn queued_head_writes_finish_before_empty_actor_retires_test() -> Nil {
  use <- runtime.with_environment("FLOODGATE_DOC_IDLE_MS", Some("0"))
  let backend = memory_store.new() |> should.be_ok
  let reads = process.new_subject()
  let controlled =
    store.Backend(..backend, has_document: fn(topic) {
      block_read(reads)
      backend.has_document(topic)
    })
  let document_session = session.start_with_backend(controlled) |> should.be_ok
  let finished = process.new_subject()
  let write = fn(sha) {
    process.send(
      finished,
      session.write_ref(
        document_session,
        "queued-head",
        "other",
        "heads/missing",
        sha,
        False,
      ),
    )
  }
  let _first = process.spawn_unlinked(fn() { write("first") })
  let #(owner, release) = process.receive(reads, 1000) |> should.be_ok
  let _second = process.spawn_unlinked(fn() { write("second") })
  runtime.await(fn() { runtime.message_count_for(owner) == Ok(1) }, 100)
  process.send(release, Nil)
  let #(same_owner, release) = process.receive(reads, 1000) |> should.be_ok
  same_owner |> should.equal(owner)
  let _third = process.spawn_unlinked(fn() { write("third") })
  runtime.await(fn() { runtime.message_count_for(owner) == Ok(2) }, 100)
  process.send(release, Nil)
  let #(same_owner, release) = process.receive(reads, 1000) |> should.be_ok
  same_owner |> should.equal(owner)
  process.send(release, Nil)
  process.receive(finished, 1000) |> should.equal(Ok(session.RefWritten))
  process.receive(finished, 1000) |> should.equal(Ok(session.RefWritten))
  process.receive(finished, 1000) |> should.equal(Ok(session.RefWritten))
  backend.get_ref("queued-head", "refs/heads/missing")
  |> should.equal(Ok("third"))
  runtime.await(fn() { session.cached_documents(document_session) == 0 }, 100)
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
