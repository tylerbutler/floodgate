//// Ephemeral CSRF-state actor for Floodgate's GitHub OAuth flow — the same
//// single-use, expiring token store `levee_oauth/state_store.gleam` keeps for
//// Levee, ported to Floodgate's own supervision tree so Floodgate's OAuth
//// support carries no cross-package dependency on the Elixir-facing
//// `levee_oauth`. `floodgate/oauth_state_logic` holds the actual rules; this
//// module only keeps that logic alive between the two requests ("begin" and
//// "callback") of one login attempt.
////
//// Deliberately NOT part of `store.Backend`: CSRF state is a few minutes of
//// process memory, not data a deployment needs to survive a restart for — an
//// in-flight login across a restart just means retrying it — so neither
//// storage backend needs a table for it, and there is no scheduled cleanup
//// timer either; `oauth_state_logic.put` prunes a bounded expiry batch on
//// every new login attempt instead.

import floodgate/oauth_state_logic as logic
import floodgate/safe_call
import gleam/erlang/process.{type Subject}
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result

pub type Message {
  Store(
    state: String,
    code_verifier: String,
    now: Int,
    ttl_seconds: Int,
    reply: Subject(Result(Nil, logic.PutError)),
  )
  Validate(state: String, now: Int, reply: Subject(Result(String, Nil)))
}

pub type StoreError {
  Rejected(logic.PutError)
  Unavailable(safe_call.CallError)
}

/// Allocate a fresh name for an oauth-state actor.
pub fn new_name() -> process.Name(Message) {
  process.new_name("floodgate_oauth_state")
}

/// Start the actor under `name`.
pub fn start_named(
  name: process.Name(Message),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new(logic.new())
  |> actor.on_message(handle)
  |> actor.named(name)
  |> actor.start
}

/// Supervisable child specification for the actor.
pub fn child_spec(
  name: process.Name(Message),
) -> supervision.ChildSpecification(Subject(Message)) {
  supervision.worker(fn() { start_named(name) })
}

/// Record a new attempt and wait for acceptance before redirecting.
pub fn store(
  subject: Subject(Message),
  state: String,
  code_verifier: String,
  now: Int,
  ttl_seconds: Int,
) -> Result(Nil, StoreError) {
  safe_call.call(subject, 1000, fn(reply) {
    Store(state:, code_verifier:, now:, ttl_seconds:, reply:)
  })
  |> result.map_error(Unavailable)
  |> result.try(fn(stored) { result.map_error(stored, Rejected) })
}

/// Validate and consume a CSRF state token. See `oauth_state_logic.take` for
/// the single-use/expiry contract this enforces.
pub fn validate_and_consume(
  subject: Subject(Message),
  state: String,
  now: Int,
) -> Result(String, Nil) {
  safe_call.call(subject, 1000, fn(reply) { Validate(state:, now:, reply:) })
  |> result.replace_error(Nil)
  |> result.flatten
}

fn handle(
  table: logic.StateTable,
  msg: Message,
) -> actor.Next(logic.StateTable, Message) {
  case msg {
    Store(state:, code_verifier:, now:, ttl_seconds:, reply:) -> {
      let #(table, stored) =
        logic.put(table, state, code_verifier, now, ttl_seconds)
      process.send(reply, stored)
      actor.continue(table)
    }
    Validate(state:, now:, reply:) -> {
      let #(table, result) = logic.take(table, state, now)
      process.send(reply, result)
      actor.continue(table)
    }
  }
}
