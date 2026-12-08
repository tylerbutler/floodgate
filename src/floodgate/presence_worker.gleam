//// Server-backed presence (`presence_v1`) — the actor that owns Floodgate's
//// side of beryl's presence registry.
////
//// This isolates Beryl's synchronous public presence calls from socket
//// callbacks. Every command below is a cast handled by this worker, and
//// results return to the originating channel through the injected `push`.
////
//// Being one actor is also what serializes join/update/leave/cleanup: an update
//// queued behind a disconnect finds no tracking ref and cannot resurrect a
//// presence the socket already gave up.
////
//// The Fluid client roster in `floodgate/document_state` (`Document.presence`) is a
//// different concern with an unfortunately similar name: that is the audience
//// behind Fluid join/leave *signals*, this is the Phoenix presence lane.

import beryl/presence
import beryl/presence/wire as presence_wire
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/json
import gleam/list
import gleam/otp/actor
import gleam/otp/supervision
import gleam/result
import gleam/set.{type Set}

/// Client→server commands are camelCase like `submitOp`; server→client frames
/// are snake_case like `connect_document_success`. That split is the existing
/// wire convention, not an inconsistency — watershed's client pins both spellings
/// (`watershed/presence.gleam`).
pub const event_join = "joinPresence"

pub const event_update = "updatePresence"

pub const event_leave = "leavePresence"

pub const event_state = "presence_state"

pub const event_error = "presence_error"

/// The `supportedFeatures` key that tells a client this lane exists. The client
/// gate is strict — present *and* boolean `true`, or it falls back to heartbeat
/// presence with no error anywhere.
pub const feature_presence_v1 = "presence_v1"

/// Fields the server owns. A client naming one at the *top level* of a presence
/// command is claiming an identity and is rejected; the same names nested inside
/// `meta` are stripped instead, since smuggling them there is harmless once
/// dropped. `document_channel.presence_meta` enforces both halves.
pub const reserved_meta_fields = [
  "phx_ref", "phx_ref_prev", "client_id", "key", "session_id", "clientId",
]

/// Deliver one event to one socket: `socket_id`, `topic`, `event`, `payload`.
///
/// Injected rather than imported so this module depends on nothing in Floodgate.
/// `document_channel` must import *this* module for the command constructors, so
/// reaching back for its channel-sender registry would be an import cycle.
pub type Push =
  fn(String, String, String, json.Json) -> Nil

pub type Message {
  Join(client_id: String, topic: String, key: String, meta: json.Json)
  /// `topic` is carried even though a tracked session already knows its own,
  /// because the `not_joined` rejection has to be pushed to a topic the socket
  /// is actually subscribed to — and by definition there is no tracked session
  /// to read one from.
  Update(client_id: String, topic: String, meta: json.Json)
  Leave(client_id: String, topic: String)
  Cleanup(client_id: String, topic: String)
  RetryCleanup(client_id: String, topic: String)
}

/// One tracked session. `ref` is beryl's opaque handle (also stamped into the
/// meta as `phx_ref`); `topic` and `key` are kept so an update can re-track
/// under the same identity without trusting the update's payload for either.
type Tracked {
  Tracked(ref: String, topic: String, key: String)
}

type State {
  State(
    presence: presence.Presence,
    push: Push,
    tracked: Dict(#(String, String), Tracked),
    cleaning: Set(#(String, String)),
    self: Subject(Message),
  )
}

/// Allocate a fresh name for a presence worker.
pub fn new_name() -> process.Name(Message) {
  process.new_name("floodgate_presence_worker")
}

/// The handle for a worker registered under `name`. Valid before the actor
/// starts and across restarts, which is what lets `document_channel` capture it
/// while the supervision tree is still being built.
pub fn from_name(name: process.Name(Message)) -> Subject(Message) {
  process.named_subject(name)
}

pub fn start_named(
  name: process.Name(Message),
  presence: presence.Presence,
  push: Push,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new(State(
    presence:,
    push:,
    tracked: dict.new(),
    cleaning: set.new(),
    self: from_name(name),
  ))
  |> actor.on_message(handle)
  |> actor.named(name)
  |> actor.start
}

pub fn child_spec(
  name: process.Name(Message),
  presence: presence.Presence,
  push: Push,
) -> supervision.ChildSpecification(Subject(Message)) {
  supervision.worker(fn() { start_named(name, presence, push) })
}

/// Register this connection's presence: snapshot, then track.
pub fn join(
  worker: Subject(Message),
  client_id: String,
  topic: String,
  key: String,
  meta: json.Json,
) -> Nil {
  process.send(worker, Join(client_id:, topic:, key:, meta:))
}

/// Replace this connection's metadata, keeping its topic and key.
pub fn update(
  worker: Subject(Message),
  client_id: String,
  topic: String,
  meta: json.Json,
) -> Nil {
  process.send(worker, Update(client_id:, topic:, meta:))
}

/// Drop this connection's presence. A connection with none is a silent no-op —
/// a duplicate leave, or one racing the socket's own cleanup, must not error.
pub fn leave(
  worker: Subject(Message),
  client_id: String,
  topic: String,
) -> Nil {
  process.send(worker, Leave(client_id:, topic:))
}

/// Drop presence because this document channel went away.
/// Socket death terminates every channel, cleaning each topic independently.
pub fn cleanup(
  worker: Subject(Message),
  client_id: String,
  topic: String,
) -> Nil {
  process.send(worker, Cleanup(client_id:, topic:))
}

/// A `presence_error` frame. Presence commands are pushes with no reply channel,
/// so a rejection has to come back as a frame of its own.
pub fn error(code: String, message: String) -> json.Json {
  json.object([
    #("code", json.string(code)),
    #("message", json.string(message)),
  ])
}

fn handle(state: State, msg: Message) -> actor.Next(State, Message) {
  case msg {
    Join(client_id:, topic:, key:, meta:) ->
      case
        set.contains(state.cleaning, #(client_id, topic)),
        dict.get(state.tracked, #(client_id, topic))
      {
        True, _ -> {
          state.push(
            client_id,
            topic,
            event_error,
            error("presence_unavailable", "presence cleanup is pending"),
          )
          actor.continue(state)
        }
        // Already tracked: this is a re-join on a live session, so re-track
        // rather than re-snapshot. Watershed silently discards a second
        // `presence_state` *and* the diffs racing it, so sending one would be
        // worse than useless.
        False, Ok(previous) ->
          actor.continue(retrack(state, client_id, previous, meta))
        False, Error(Nil) -> {
          // Snapshot *before* tracking, so the joiner learns of its own session
          // from the diff beryl's `on_diff` broadcasts, not from the snapshot.
          // A remote diff racing the snapshot is just a diff the client queues,
          // which is why this needs no lock on the topic.
          let tracked = {
            use entries <- result.try(presence.list(state.presence, topic))
            state.push(
              client_id,
              topic,
              event_state,
              presence_wire.encode_state(entries),
            )
            presence.track(state.presence, topic, key, client_id, meta)
            |> result.replace_error(Nil)
          }
          case tracked {
            Ok(ref) ->
              actor.continue(
                State(
                  ..state,
                  tracked: dict.insert(
                    state.tracked,
                    #(client_id, topic),
                    Tracked(ref:, topic:, key:),
                  ),
                ),
              )
            Error(_) -> {
              state.push(
                client_id,
                topic,
                event_error,
                error("presence_unavailable", "presence tracking failed"),
              )
              actor.continue(state)
            }
          }
        }
      }

    Update(client_id:, topic:, meta:) ->
      case dict.get(state.tracked, #(client_id, topic)) {
        Error(Nil) -> {
          state.push(
            client_id,
            topic,
            event_error,
            error("not_joined", "this connection has no presence to update"),
          )
          actor.continue(state)
        }
        Ok(previous) ->
          actor.continue(retrack(state, client_id, previous, meta))
      }

    Leave(client_id:, topic:) | Cleanup(client_id:, topic:) ->
      case set.contains(state.cleaning, #(client_id, topic)) {
        True -> actor.continue(state)
        False ->
          untracked(
            State(
              ..state,
              tracked: dict.delete(state.tracked, #(client_id, topic)),
              cleaning: set.insert(state.cleaning, #(client_id, topic)),
            ),
            client_id,
            topic,
          )
      }
    RetryCleanup(client_id:, topic:) ->
      case set.contains(state.cleaning, #(client_id, topic)) {
        True -> untracked(state, client_id, topic)
        False -> actor.continue(state)
      }
  }
}

/// Recover refs from Beryl so cleanup also works after worker state loss.
fn untracked(
  state: State,
  client_id: String,
  topic: String,
) -> actor.Next(State, Message) {
  let removed = {
    // A successful queued no-op fences mutations that outlived their timeout.
    use Nil <- result.try(
      presence.untrack(state.presence, "") |> result.replace_error(Nil),
    )
    use entries <- result.try(presence.list(state.presence, topic))
    list.try_fold(entries, Nil, fn(_, entry) {
      case entry.session_id == client_id {
        False -> Ok(Nil)
        True -> {
          use ref <- result.try(
            json.parse(
              json.to_string(entry.meta),
              decode.field("phx_ref", decode.string, decode.success),
            )
            |> result.replace_error(Nil),
          )
          // Beryl only removes refs owned by this presence actor.
          presence.untrack(state.presence, ref) |> result.replace_error(Nil)
        }
      }
    })
  }
  case removed {
    Ok(Nil) ->
      actor.continue(
        State(
          ..state,
          cleaning: set.delete(state.cleaning, #(client_id, topic)),
        ),
      )
    Error(Nil) -> {
      state.push(
        client_id,
        topic,
        event_error,
        error("presence_unavailable", "presence cleanup failed"),
      )
      io.println_error("Presence cleanup failed for " <> topic <> "; retrying")
      let _ =
        process.send_after(state.self, 100, RetryCleanup(client_id:, topic:))
      actor.continue(state)
    }
  }
}

/// Replace a tracked session's metadata under its existing topic and key.
fn retrack(
  state: State,
  client_id: String,
  previous: Tracked,
  meta: json.Json,
) -> State {
  case presence.update(state.presence, previous.ref, meta) {
    Ok(ref) ->
      State(
        ..state,
        tracked: dict.insert(
          state.tracked,
          #(client_id, previous.topic),
          Tracked(..previous, ref: ref),
        ),
      )
    Error(presence.UnknownRef(ref: _)) ->
      case
        presence.track(
          state.presence,
          previous.topic,
          previous.key,
          client_id,
          meta,
        )
      {
        Ok(ref) ->
          State(
            ..state,
            tracked: dict.insert(
              state.tracked,
              #(client_id, previous.topic),
              Tracked(..previous, ref: ref),
            ),
          )
        Error(_) -> {
          state.push(
            client_id,
            previous.topic,
            event_error,
            error("presence_unavailable", "presence tracking failed"),
          )
          state
        }
      }
    Error(presence.RequestFailed(_)) | Error(presence.UpdateInvalidCrdtState) -> {
      state.push(
        client_id,
        previous.topic,
        event_error,
        error("presence_unavailable", "presence update failed"),
      )
      state
    }
  }
}
