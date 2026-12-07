//// Recoverable calls with isolated reply ownership.
////
//// The pinned gleam_erlang process.call raises before demonitoring on timeout
//// or death, and exposes no reply aliases. Catching it in a surviving caller
//// retains monitors and late replies. This adapter uses typed core selectors
//// in one short-lived, unlinked process per call. Only that process owns the
//// target reply subject; late replies therefore cannot reach the caller.
////
//// The caller waits for the helper's result or death, not a second timeout.
//// It cannot abandon a helper response. Both processes release their monitors
//// on every return and exception; caller death also stops a waiting helper.
//// This costs a process and an extra message hop per call, without replay.

import exception
import gleam/erlang/process.{type Subject}

pub type CallError {
  /// The operation may still complete. Never retry based on a later PID check.
  Timeout
  Unavailable
  TargetExited(process.ExitReason)
  HelperExited(process.ExitReason)
  /// A receipt-aware target exited before admitting the request.
  NotDispatched
}

type Event(reply) {
  Reply(reply)
  Admitted
  TargetDown(process.ExitReason)
  CallerDown
}

type Outcome(reply) {
  Completed(Result(reply, CallError))
  HelperDown(process.ExitReason)
}

/// Send once and return the reply or a classified failure. The request
/// constructor runs in the helper, so it must not rely on the caller's PID.
pub fn call(
  subject: Subject(message),
  timeout: Int,
  make_request: fn(Subject(reply)) -> message,
) -> Result(reply, CallError) {
  perform_call(subject, timeout, False, fn(reply, _) { make_request(reply) })
}

/// The target must send the receipt before executing any request work.
/// Receipt and reply signals precede its DOWN signal, so only an absent
/// receipt proves that a failed call can be retried without replay.
pub fn call_admitted(
  subject: Subject(message),
  timeout: Int,
  make_request: fn(Subject(reply), Subject(Nil)) -> message,
) -> Result(reply, CallError) {
  perform_call(subject, timeout, True, make_request)
}

fn perform_call(
  subject: Subject(message),
  timeout: Int,
  require_admission: Bool,
  make_request: fn(Subject(reply), Subject(Nil)) -> message,
) -> Result(reply, CallError) {
  let caller = process.self()
  let completed = process.new_subject()
  let helper =
    process.spawn_unlinked(fn() {
      let caller_monitor = process.monitor(caller)
      use <- exception.defer(fn() { process.demonitor_process(caller_monitor) })
      case process.subject_owner(subject) {
        Error(Nil) ->
          process.send(
            completed,
            Error(case require_admission {
              True -> NotDispatched
              False -> Unavailable
            }),
          )
        Ok(target) -> {
          let target_monitor = process.monitor(target)
          use <- exception.defer(fn() {
            process.demonitor_process(target_monitor)
          })
          let reply = process.new_subject()
          let admitted = process.new_subject()
          let deadline = now_ms() + timeout
          send_to_subject_owner(subject, target, make_request(reply, admitted))
          let selector =
            process.new_selector()
            |> process.select_map(reply, Reply)
            |> process.select_map(admitted, fn(_) { Admitted })
            |> process.select_specific_monitor(target_monitor, fn(down) {
              TargetDown(exit_reason(down))
            })
            |> process.select_specific_monitor(caller_monitor, fn(_) {
              CallerDown
            })
          await_reply(selector, completed, deadline, !require_admission)
        }
      }
    })
  let monitor = process.monitor(helper)
  use <- exception.defer(fn() { process.demonitor_process(monitor) })
  case
    process.new_selector()
    |> process.select_map(completed, Completed)
    |> process.select_specific_monitor(monitor, fn(down) {
      HelperDown(exit_reason(down))
    })
    |> process.selector_receive_forever
  {
    Completed(result) -> {
      // Do not return until the reply owner has released its monitors and
      // exited. Even a very late target reply now has no surviving mailbox.
      let _ =
        process.new_selector()
        |> process.select_specific_monitor(monitor, fn(down) { down })
        |> process.selector_receive_forever
      result
    }
    HelperDown(reason) -> Error(HelperExited(reason))
  }
}

fn await_reply(
  selector: process.Selector(Event(reply)),
  completed: Subject(Result(reply, CallError)),
  deadline: Int,
  admitted: Bool,
) -> Nil {
  case process.selector_receive(selector, remaining(deadline)) {
    Ok(CallerDown) -> Nil
    Ok(Admitted) -> await_reply(selector, completed, deadline, True)
    Ok(Reply(value)) -> process.send(completed, Ok(value))
    Error(Nil) -> process.send(completed, Error(Timeout))
    Ok(TargetDown(reason)) ->
      // A deadline remains indeterminate even when no receipt was observed.
      process.send(
        completed,
        Error(case now_ms() >= deadline, admitted {
          True, _ -> Timeout
          False, False -> NotDispatched
          False, True -> TargetExited(reason)
        }),
      )
  }
}

fn remaining(deadline: Int) -> Int {
  let remaining = deadline - now_ms()
  case remaining > 0 {
    True -> remaining
    False -> 0
  }
}

fn exit_reason(down: process.Down) -> process.ExitReason {
  case down {
    process.ProcessDown(_, _, reason) | process.PortDown(_, _, reason) -> reason
  }
}

// gleam_time exposes wall-clock timestamps, not monotonic durations. Reuse
// the repository's existing monotonic clock export for deadline comparisons.
@external(erlang, "floodgate_ffi", "now_ms")
fn now_ms() -> Int

// Keep the subject's message tag, but never resolve its name a second time.
@external(erlang, "floodgate_ffi", "send_to_subject_owner")
fn send_to_subject_owner(
  subject: Subject(message),
  target: process.Pid,
  message: message,
) -> Nil
