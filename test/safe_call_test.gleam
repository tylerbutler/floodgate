import exception
import floodgate/memory_store
import floodgate/safe_call
import floodgate/session
import floodgate/store
import gleam/erlang/process
import gleam/list
import gleam/otp/actor
import gleeunit/should
import runtime_test_support as runtime

type Message {
  Hold(process.Subject(Nil))
  Flush(process.Subject(Nil))
}

type Mutation {
  Record(process.Subject(process.Pid))
}

pub fn named_replacement_never_receives_an_unmonitored_request_test() -> Nil {
  let name = process.new_name("safe_call_replacement")
  let old =
    actor.new(0)
    |> actor.on_message(fn(writes, message) {
      let Record(reply) = message
      process.send(reply, process.self())
      actor.continue(writes + 1)
    })
    |> actor.named(name)
    |> actor.start
    |> should.be_ok
  use <- exception.defer(fn() {
    process.unlink(old.pid)
    process.kill(old.pid)
  })
  let entered = process.new_subject()
  let finished = process.new_subject()
  let _caller =
    process.spawn_unlinked(fn() {
      process.send(
        finished,
        safe_call.call(process.named_subject(name), 5000, fn(reply) {
          let release = process.new_subject()
          process.send(entered, release)
          process.receive(release, 1000) |> should.equal(Ok(Nil))
          Record(reply)
        }),
      )
    })
  // Request construction is after resolution and monitoring, before sending.
  let release = process.receive(entered, 1000) |> should.be_ok
  process.unregister(name) |> should.equal(Ok(Nil))
  let replacement =
    actor.new(0)
    |> actor.on_message(fn(writes, message) {
      let Record(reply) = message
      process.send(reply, process.self())
      actor.continue(writes + 1)
    })
    |> actor.named(name)
    |> actor.start
    |> should.be_ok
  use <- exception.defer(fn() {
    process.unlink(replacement.pid)
    process.kill(replacement.pid)
  })
  process.send(release, Nil)
  // Both processes remain alive: the reply identifies exactly which one
  // executed the mutation, without relying on ordering between senders.
  process.receive(finished, 1000) |> should.equal(Ok(Ok(old.pid)))
}

pub fn repeated_timeouts_release_monitors_and_abandon_late_replies_test() -> Nil {
  let observed = process.new_subject()
  let target =
    actor.new([])
    |> actor.on_message(fn(pending, message) {
      case message {
        Hold(reply) -> {
          process.send(observed, reply)
          actor.continue([reply, ..pending])
        }
        Flush(done) -> {
          list.each(pending, fn(reply) { process.send(reply, Nil) })
          process.send(done, Nil)
          actor.continue([])
        }
      }
    })
    |> actor.start
    |> should.be_ok
  use <- exception.defer(fn() {
    process.unlink(target.pid)
    process.kill(target.pid)
  })
  let monitors = runtime.monitor_count()
  let messages = runtime.message_count()
  list.each(list.repeat(Nil, 10), fn(_) {
    safe_call.call(target.data, 5, Hold)
    |> should.equal(Error(safe_call.Timeout))
    let reply = process.receive(observed, 1000) |> should.be_ok
    let reply_owner = process.subject_owner(reply) |> should.be_ok
    process.is_alive(reply_owner) |> should.be_false
    runtime.monitor_count() |> should.equal(monitors)
  })
  let done = process.new_subject()
  process.send(target.data, Flush(done))
  process.receive(done, 1000) |> should.equal(Ok(Nil))
  runtime.monitor_count() |> should.equal(monitors)
  runtime.message_count() |> should.equal(messages)
}

pub fn monitored_death_and_request_exceptions_remain_isolated_test() -> Nil {
  let ready = process.new_subject()
  let target =
    process.spawn_unlinked(fn() {
      let subject = process.new_subject()
      process.send(ready, subject)
      let assert Hold(_reply) = process.receive_forever(subject)
      Nil
    })
  let subject = process.receive(ready, 1000) |> should.be_ok
  let monitors = runtime.monitor_count()
  let assert Error(safe_call.TargetExited(process.Normal)) =
    safe_call.call(subject, 1000, Hold)
  process.is_alive(target) |> should.be_false
  let assert Error(safe_call.HelperExited(_)) =
    safe_call.call(subject, 1000, fn(_) {
      panic as "request construction failed"
    })
  runtime.monitor_count() |> should.equal(monitors)
}

pub fn admission_distinguishes_normal_exit_before_and_after_execution_test() -> Nil {
  list.each([False, True], fn(admit) {
    let ready = process.new_subject()
    let _target =
      process.spawn_unlinked(fn() {
        let subject = process.new_subject()
        process.send(ready, subject)
        let #(_reply, receipt) = process.receive_forever(subject)
        case admit {
          True -> process.send(receipt, Nil)
          False -> Nil
        }
      })
    let subject = process.receive(ready, 1000) |> should.be_ok
    safe_call.call_admitted(subject, 1000, fn(reply, receipt) {
      #(reply, receipt)
    })
    |> should.equal(case admit {
      False -> Error(safe_call.NotDispatched)
      True -> Error(safe_call.TargetExited(process.Normal))
    })
  })
}

pub fn death_observed_after_deadline_is_still_a_timeout_test() -> Nil {
  let ready = process.new_subject()
  let observed = process.new_subject()
  let target =
    process.spawn_unlinked(fn() {
      let subject = process.new_subject()
      let release = process.new_subject()
      process.send(ready, #(subject, release))
      process.send(observed, process.receive_forever(subject))
      process.receive_forever(release)
    })
  let #(subject, release) = process.receive(ready, 1000) |> should.be_ok
  let finished = process.new_subject()
  let _caller =
    process.spawn_unlinked(fn() {
      process.send(finished, safe_call.call(subject, 1000, fn(reply) { reply }))
    })
  let reply = process.receive(observed, 1000) |> should.be_ok
  let helper = process.subject_owner(reply) |> should.be_ok
  let monitor = process.monitor(target)
  runtime.suspend(helper) |> should.be_true
  {
    use <- exception.defer(fn() { runtime.resume(helper) })
    process.sleep(1100)
    process.send(release, Nil)
    let assert Ok(process.ProcessDown(_, _, process.Normal)) =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(down) { down })
      |> process.selector_receive(1000)
    process.demonitor_process(monitor)
  }
  process.receive(finished, 1000)
  |> should.equal(Ok(Error(safe_call.Timeout)))
}

pub fn helper_stops_when_its_caller_dies_test() -> Nil {
  let observed = process.new_subject()
  let target =
    actor.new(Nil)
    |> actor.on_message(fn(_, reply) {
      process.send(observed, reply)
      actor.continue(Nil)
    })
    |> actor.start
    |> should.be_ok
  use <- exception.defer(fn() {
    process.unlink(target.pid)
    process.kill(target.pid)
  })
  let caller =
    process.spawn_unlinked(fn() {
      safe_call.call(target.data, 60_000, fn(reply) { reply })
    })
  let reply = process.receive(observed, 1000) |> should.be_ok
  let helper = process.subject_owner(reply) |> should.be_ok
  let monitor = process.monitor(helper)
  process.kill(caller)
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)
}

pub fn timeout_is_not_replayed_when_actor_dies_before_caller_resumes_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let entered = process.new_subject()
  let recovery_reads = process.new_subject()
  let blocked =
    store.Backend(
      ..backend,
      get_ops: fn(topic) {
        process.send(recovery_reads, Nil)
        backend.get_ops(topic)
      },
      put_op: fn(topic, sequence_number, body) {
        let release = process.new_subject()
        process.send(entered, release)
        process.receive(release, session.call_timeout_ms + 5000)
        |> should.equal(Ok(Nil))
        backend.put_op(topic, sequence_number, body) |> should.be_ok
        process.kill(process.self())
        Ok(Nil)
      },
    )
  let document_session = session.start_with_backend(blocked) |> should.be_ok
  let topic = store.topic("timeout-death", "document")
  session.join(document_session, topic, "writer") |> should.be_ok
  drain(recovery_reads)
  let owner = session.document_owner(document_session, topic) |> should.be_ok
  let monitor = process.monitor(owner)
  let finished = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      process.send(
        finished,
        session.submit(document_session, topic, "writer", 1, 0, "durable"),
      )
    })
  let release = process.receive(entered, 1000) |> should.be_ok
  runtime.suspend(caller) |> should.be_true
  {
    use <- exception.defer(fn() { runtime.resume(caller) })
    // Let the deadline pass while the *caller* cannot run. Then complete the
    // durable write and kill the actor before allowing the caller to resume.
    process.sleep(session.call_timeout_ms + 100)
    process.send(release, Nil)
    let assert Ok(process.ProcessDown(_, _, process.Killed)) =
      process.new_selector()
      |> process.select_specific_monitor(monitor, fn(down) { down })
      |> process.selector_receive(1000)
    process.demonitor_process(monitor)
  }
  process.receive(finished, 2000) |> should.equal(Ok(Error(Nil)))
  // A retry would start/recover a replacement, even if replay then got nacked.
  process.receive(recovery_reads, 0) |> should.equal(Error(Nil))
  backend.get_ops(topic) |> should.equal(Ok([#(1, "durable")]))
}

fn drain(subject: process.Subject(Nil)) -> Nil {
  case process.receive(subject, 0) {
    Ok(Nil) -> drain(subject)
    Error(Nil) -> Nil
  }
}
