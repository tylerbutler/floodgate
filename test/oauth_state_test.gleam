import floodgate/oauth_state
import floodgate/oauth_state_logic
import floodgate/safe_call
import gleam/erlang/process
import gleam/int
import gleeunit/should

/// A thin smoke test for the actor wrapper — the single-use/expiry contract
/// itself is exhaustively covered by `oauth_state_logic_test.gleam` against
/// the pure `Dict` operations directly, with no actor involved.
pub fn store_and_validate_through_the_actor_test() -> Nil {
  let name = oauth_state.new_name()
  let assert Ok(started) = oauth_state.start_named(name)
  let subject = started.data

  oauth_state.store(subject, "state-1", "verifier-1", 1000, 180)
  |> should.equal(Ok(Nil))

  oauth_state.validate_and_consume(subject, "state-1", 1001)
  |> should.equal(Ok("verifier-1"))

  // Single-use: a second validate of the same state fails.
  oauth_state.validate_and_consume(subject, "state-1", 1001)
  |> should.be_error
}

pub fn validate_an_expired_state_through_the_actor_fails_test() -> Nil {
  let name = oauth_state.new_name()
  let assert Ok(started) = oauth_state.start_named(name)
  let subject = started.data

  oauth_state.store(subject, "state-1", "verifier-1", 1000, 1)
  |> should.equal(Ok(Nil))

  oauth_state.validate_and_consume(subject, "state-1", 1180)
  |> should.be_error
}

pub fn missing_and_dead_oauth_actors_return_errors_test() -> Nil {
  let name = oauth_state.new_name()
  let subject = process.named_subject(name)
  oauth_state.store(subject, "state", "verifier", 1000, 180)
  |> should.equal(Error(oauth_state.Unavailable(safe_call.Unavailable)))
  oauth_state.validate_and_consume(subject, "state", 1000)
  |> should.equal(Error(Nil))
  let started = oauth_state.start_named(name) |> should.be_ok
  let monitor = process.monitor(started.pid)
  process.unlink(started.pid)
  process.kill(started.pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
    |> should.be_ok
  process.demonitor_process(monitor)
  oauth_state.validate_and_consume(subject, "state", 1000)
  |> should.equal(Error(Nil))
  oauth_state.store(subject, "state", "verifier", 1000, 180)
  |> should.equal(Error(oauth_state.Unavailable(safe_call.Unavailable)))
}

pub fn actor_acknowledges_capacity_and_expiry_test() -> Nil {
  let started = oauth_state.start_named(oauth_state.new_name()) |> should.be_ok
  let subject = started.data
  int.range(1, 10_001, Nil, fn(_accumulator, number) {
    oauth_state.store(subject, int.to_string(number), "verifier", 1000, 180)
    |> should.equal(Ok(Nil))
  })
  oauth_state.store(subject, "overflow", "verifier", 1000, 180)
  |> should.equal(
    Error(oauth_state.Rejected(oauth_state_logic.CapacityReached)),
  )
  oauth_state.store(subject, "1", "replacement", 1000, 180)
  |> should.equal(
    Error(oauth_state.Rejected(oauth_state_logic.StateAlreadyPresent)),
  )
  oauth_state.validate_and_consume(subject, "1", 1000)
  |> should.equal(Ok("verifier"))
  oauth_state.store(subject, "fresh", "fresh", 1180, 180)
  |> should.equal(Ok(Nil))
}
