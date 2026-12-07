//// Server-backed presence (`presence_v1`) — issue #87.
////
//// The frame shapes asserted here are the ones watershed's client decoders
//// require, lifted from its `sluice/frames_test` and `sluice/core_test`. Two
//// details are load-bearing and fail *silently* if wrong: `phx_ref` must be
//// present on every meta (watershed drops a meta without one), and `client_id`
//// must be too (without it every session in the roster collapses to `""`).

import beryl
import beryl/channel
import beryl/presence
import beryl/socket
import beryl/transport
import beryl/wire
import beryl/wire/codec
import dewdrop/server
import floodgate
import floodgate/auth
import floodgate/document_channel
import floodgate/memory_store
import floodgate/presence_worker
import floodgate/session
import floodgate/store
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor
import gleam/string
import gleeunit/should
import runtime_test_support as runtime

const secret = "presence-test-secret"

const tenant = "fluid"

@external(erlang, "floodgate_ffi", "now_seconds")
fn now() -> Int

fn token_for(document_id: String, user: String) -> String {
  auth.mint_token(
    tenant,
    document_id,
    ["doc:read", "doc:write"],
    user,
    secret,
    now(),
    3600,
  )
}

// ── Metadata validation (pure) ───────────────────────────────────────────────

fn parse(payload: String) -> dynamic.Dynamic {
  let assert Ok(value) = json.parse(payload, decode.dynamic)
  value
}

fn meta_of(payload: String, client_id: String) -> Result(String, String) {
  case document_channel.presence_meta(parse(payload), client_id) {
    Ok(meta) -> Ok(json.to_string(meta))
    Error(frame) -> Error(json.to_string(frame))
  }
}

/// A well-formed command yields the app's fields plus the server's session id.
pub fn presence_meta_stamps_the_server_session_id_test() -> Nil {
  let assert Ok(meta) = meta_of("{\"meta\":{\"panel\":\"sudoku\"}}", "client-7")

  meta |> string.contains("\"client_id\":\"client-7\"") |> should.be_true
  meta |> string.contains("\"panel\":\"sudoku\"") |> should.be_true
}

/// A server-owned name at the command's *top level* is an identity claim, and is
/// rejected rather than ignored.
pub fn claiming_a_server_owned_field_is_rejected_test() -> Nil {
  ["key", "clientId", "session_id", "phx_ref", "phx_ref_prev"]
  |> list.each(fn(field) {
    let assert Error(frame) =
      meta_of(
        "{\"" <> field <> "\":\"mine\",\"meta\":{\"panel\":\"x\"}}",
        "client-7",
      )
    frame |> string.contains("\"code\":\"invalid_meta\"") |> should.be_true
    frame
    |> string.contains("the server owns key, session, and ref")
    |> should.be_true
  })
}

/// The same names *inside* `meta` are smuggled rather than claimed: strip them
/// and keep the command, so the server's own values reach the wire.
pub fn reserved_fields_inside_meta_are_replaced_test() -> Nil {
  let assert Ok(meta) =
    meta_of(
      "{\"meta\":{\"client_id\":\"forged\",\"phx_ref\":\"forged\",\"panel\":\"x\"}}",
      "client-7",
    )

  meta |> string.contains("forged") |> should.be_false
  meta |> string.contains("\"client_id\":\"client-7\"") |> should.be_true
  meta |> string.contains("\"panel\":\"x\"") |> should.be_true
}

/// Metadata must be an object: the `metas` shape puts `phx_ref` and `client_id`
/// alongside the app's fields, and a scalar or array leaves nowhere to put them.
pub fn non_object_metadata_is_rejected_test() -> Nil {
  ["{\"meta\":\"sudoku\"}", "{\"meta\":[1,2]}", "{\"meta\":7}", "{}", "[]"]
  |> list.each(fn(payload) {
    let assert Error(frame) = meta_of(payload, "client-7")
    frame |> string.contains("\"code\":\"invalid_meta\"") |> should.be_true
    frame
    |> string.contains("presence metadata must be a JSON object")
    |> should.be_true
  })
}

// ── Wire frames, end to end ──────────────────────────────────────────────────

fn attach(
  channels: beryl.Sockets,
  socket_id: String,
) -> process.Subject(String) {
  let sent = process.new_subject()
  let assert Ok(owner) = transport.runtime_pid(channels)
  let assert Ok(Nil) =
    transport.admit_socket(
      sockets: channels,
      owner: owner,
      socket_id: socket_id,
      send: fn(text) {
        process.send(sent, text)
        Ok(Nil)
      },
      send_binary: fn(_binary) { Ok(Nil) },
      codec: None,
      seed: socket.empty_seed(),
      close: fn() { Nil },
    )
  sent
}

fn route(channels: beryl.Sockets, socket_id: String, frame: String) -> Nil {
  let assert Ok(decoded) =
    codec.decode_text(transport.active_codec(channels))(frame)
  let assert Ok(Nil) = transport.route_decoded(channels, socket_id, decoded)
  Nil
}

fn phoenix_event(
  document_id: String,
  event: String,
  payload: String,
) -> String {
  "[\"1\",null,\"document:"
  <> tenant
  <> ":"
  <> document_id
  <> "\",\""
  <> event
  <> "\","
  <> payload
  <> "]"
}

fn connect(
  channels: beryl.Sockets,
  document_id: String,
  token: String,
  socket_id: String,
) -> Nil {
  route(
    channels,
    socket_id,
    "[\"1\",\"1\",\"document:"
      <> tenant
      <> ":"
      <> document_id
      <> "\",\"phx_join\",{\"token\":\""
      <> token
      <> "\"}]",
  )
  route(
    channels,
    socket_id,
    phoenix_event(
      document_id,
      "connect_document",
      "{\"tenantId\":\""
        <> tenant
        <> "\",\"id\":\""
        <> document_id
        <> "\",\"token\":\""
        <> token
        <> "\",\"mode\":\"write\",\"client\":{},\"versions\":[\"^0.4.0\"]}",
    ),
  )
}

fn drain(sent: process.Subject(String)) -> Nil {
  case process.receive(sent, 200) {
    Ok(_) -> drain(sent)
    Error(Nil) -> Nil
  }
}

fn join_presence(
  channels: beryl.Sockets,
  document_id: String,
  socket_id: String,
  meta: String,
) -> Nil {
  route(
    channels,
    socket_id,
    phoenix_event(document_id, "joinPresence", "{\"meta\":" <> meta <> "}"),
  )
}

/// The next frame carrying `event`, discarding anything queued ahead of it.
/// Presence frames interleave with op traffic from the same join, and this is
/// about presence.
fn next(sent: process.Subject(String), event: String) -> String {
  let assert Ok(frame) = process.receive(sent, 1000)
  case string.contains(frame, "\"" <> event <> "\"") {
    True -> frame
    False -> next(sent, event)
  }
}

/// A Phoenix v2 frame is `[join_ref, ref, topic, event, payload]` — and on a
/// server push the first two are `null`, so this decodes the array rather than
/// splitting on punctuation.
fn payload_of(frame: String) -> dynamic.Dynamic {
  let assert Ok([_, _, _, _, payload]) =
    json.parse(frame, decode.list(decode.dynamic))
  payload
}

/// `{key: {metas: [...]}}` as `#(key, [meta json string])`, keys sorted.
fn groups(payload: dynamic.Dynamic) -> List(#(String, List(String))) {
  let assert Ok(grouped) =
    decode.run(
      payload,
      decode.dict(
        decode.string,
        decode.at(["metas"], decode.list(decode.dynamic)),
      ),
    )
  grouped
  |> dict.to_list
  |> list.map(fn(group) {
    #(
      group.0,
      list.map(group.1, fn(meta) {
        json.to_string(document_channel.dynamic_to_json(meta))
      }),
    )
  })
  |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
}

fn side(
  payload: dynamic.Dynamic,
  name: String,
) -> List(#(String, List(String))) {
  let assert Ok(inner) = decode.run(payload, decode.at([name], decode.dynamic))
  groups(inner)
}

fn start(document_id: String) -> #(beryl.Sockets, String) {
  let assert Ok(#(channels, _session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })
  #(channels, token_for(document_id, "alice"))
}

/// The capability, without which every watershed client silently negotiates down
/// to heartbeat presence. The gate is strict: present *and* boolean `true`.
pub fn handshake_advertises_presence_v1_test() -> Nil {
  let document_id = "presence-capability"
  let #(channels, token) = start(document_id)
  let sent = attach(channels, "s-cap")
  connect(channels, document_id, token, "s-cap")

  let frame = next(sent, "connect_document_success")
  let assert Ok(supported) =
    decode.run(
      payload_of(frame),
      decode.at(["supportedFeatures", "presence_v1"], decode.bool),
    )
  supported |> should.be_true
}

/// Phoenix's join ordering: the snapshot is taken *before* the joiner is
/// tracked, so it learns of its own session from the diff that follows. A
/// snapshot already containing the joiner would make the diff a duplicate.
pub fn joining_sends_state_then_broadcasts_a_diff_test() -> Nil {
  let document_id = "presence-join"
  let #(channels, token) = start(document_id)
  let sent = attach(channels, "s-join")
  connect(channels, document_id, token, "s-join")
  drain(sent)

  join_presence(channels, document_id, "s-join", "{\"panel\":\"sudoku\"}")

  groups(payload_of(next(sent, "presence_state"))) |> should.equal([])

  let diff = payload_of(next(sent, "presence_diff"))
  side(diff, "leaves") |> should.equal([])
  let assert [#("alice", [meta])] = side(diff, "joins")
  meta |> string.contains("\"client_id\":\"s-join\"") |> should.be_true
  meta |> string.contains("\"panel\":\"sudoku\"") |> should.be_true
  // Required by watershed's decoder — a meta without it is dropped entirely.
  meta |> string.contains("phx_ref") |> should.be_true
}

pub fn presence_diffs_only_reach_their_document_test() -> Nil {
  let document_id = "presence-isolated"
  let #(channels, token) = start(document_id)
  let joined = attach(channels, "s-isolated")
  let other = attach(channels, "s-other-doc")
  connect(channels, document_id, token, "s-isolated")
  connect(
    channels,
    "presence-other",
    token_for("presence-other", "bob"),
    "s-other-doc",
  )
  drain(joined)
  drain(other)

  join_presence(channels, document_id, "s-isolated", "{\"panel\":\"sudoku\"}")
  let _ = next(joined, "presence_state")
  let _ = next(joined, "presence_diff")
  process.receive(other, 300) |> should.equal(Error(Nil))
}

/// The property heartbeat presence cannot have: a late joiner has the full
/// roster immediately, with no wait for anyone's next heartbeat.
pub fn a_late_joiner_receives_the_existing_roster_test() -> Nil {
  let document_id = "presence-late"
  let #(channels, token) = start(document_id)
  let first = attach(channels, "s-late-1")
  connect(channels, document_id, token, "s-late-1")
  join_presence(channels, document_id, "s-late-1", "{\"panel\":\"sudoku\"}")
  drain(first)

  let second = attach(channels, "s-late-2")
  connect(channels, document_id, token_for(document_id, "bob"), "s-late-2")
  drain(second)
  join_presence(channels, document_id, "s-late-2", "{\"panel\":\"text\"}")

  let assert [#("alice", [meta])] =
    groups(payload_of(next(second, "presence_state")))
  meta |> string.contains("\"client_id\":\"s-late-1\"") |> should.be_true
  meta |> string.contains("\"panel\":\"sudoku\"") |> should.be_true
}

/// Two tabs of one user are two sessions under one key, not one overwriting the
/// other — which is exactly what the `{key: {metas: [...]}}` grouping is for.
pub fn two_sessions_share_one_key_test() -> Nil {
  let document_id = "presence-two-tabs"
  let #(channels, token) = start(document_id)
  let first = attach(channels, "s-tab-1")
  let second = attach(channels, "s-tab-2")
  connect(channels, document_id, token, "s-tab-1")
  connect(channels, document_id, token, "s-tab-2")
  join_presence(channels, document_id, "s-tab-1", "{\"panel\":\"a\"}")
  join_presence(channels, document_id, "s-tab-2", "{\"panel\":\"b\"}")
  drain(first)
  drain(second)

  let third = attach(channels, "s-tab-3")
  connect(channels, document_id, token_for(document_id, "bob"), "s-tab-3")
  drain(third)
  join_presence(channels, document_id, "s-tab-3", "{\"panel\":\"c\"}")

  let assert [#("alice", metas)] =
    groups(payload_of(next(third, "presence_state")))
  list.length(metas) |> should.equal(2)

  // And they leave independently: one tab closing must not take the other's
  // session with it, which is what keying on session rather than user buys.
  drain(third)
  transport.socket_disconnected(channels, "s-tab-1")
  let assert [#("alice", [gone])] =
    side(payload_of(next(third, "presence_diff")), "leaves")
  gone |> string.contains("\"client_id\":\"s-tab-1\"") |> should.be_true

  // A fresh snapshot confirms it: alice is down to one session, not zero.
  let fourth = attach(channels, "s-tab-4")
  connect(channels, document_id, token_for(document_id, "carol"), "s-tab-4")
  drain(fourth)
  join_presence(channels, document_id, "s-tab-4", "{\"panel\":\"d\"}")

  let assert [#("alice", [survivor]), #("bob", [_])] =
    groups(payload_of(next(fourth, "presence_state")))
  survivor |> string.contains("\"client_id\":\"s-tab-2\"") |> should.be_true
}

/// An update atomically replaces the metadata under the same key.
pub fn updating_emits_one_replacement_diff_test() -> Nil {
  let document_id = "presence-update"
  let #(channels, token) = start(document_id)
  let sent = attach(channels, "s-upd")
  connect(channels, document_id, token, "s-upd")
  join_presence(channels, document_id, "s-upd", "{\"panel\":\"sudoku\"}")
  drain(sent)

  route(
    channels,
    "s-upd",
    phoenix_event(
      document_id,
      "updatePresence",
      "{\"meta\":{\"panel\":\"text\"}}",
    ),
  )

  let replacement = payload_of(next(sent, "presence_diff"))
  let assert [#("alice", [old])] = side(replacement, "leaves")
  old |> string.contains("\"panel\":\"sudoku\"") |> should.be_true

  let assert [#("alice", [new])] = side(replacement, "joins")
  new |> string.contains("\"panel\":\"text\"") |> should.be_true
  process.receive(sent, 300) |> should.equal(Error(Nil))
}

/// An explicit leave removes the session, and a duplicate leave is a silent
/// no-op — deliberately asymmetric with update, which errors.
pub fn leaving_broadcasts_only_leaves_and_repeats_are_silent_test() -> Nil {
  let document_id = "presence-leave"
  let #(channels, token) = start(document_id)
  let sent = attach(channels, "s-leave")
  connect(channels, document_id, token, "s-leave")
  join_presence(channels, document_id, "s-leave", "{\"panel\":\"sudoku\"}")
  drain(sent)

  route(channels, "s-leave", phoenix_event(document_id, "leavePresence", "{}"))

  let diff = payload_of(next(sent, "presence_diff"))
  side(diff, "joins") |> should.equal([])
  let assert [#("alice", [_])] = side(diff, "leaves")

  route(channels, "s-leave", phoenix_event(document_id, "leavePresence", "{}"))
  process.receive(sent, 300) |> should.equal(Error(Nil))
}

/// Socket loss removes presence with no browser involvement — the property
/// server presence exists for, which a TTL can only approximate.
pub fn disconnect_removes_presence_for_the_survivors_test() -> Nil {
  let document_id = "presence-disconnect"
  let #(channels, token) = start(document_id)
  let leaving = attach(channels, "s-dc-1")
  let survivor = attach(channels, "s-dc-2")
  connect(channels, document_id, token, "s-dc-1")
  connect(channels, document_id, token_for(document_id, "bob"), "s-dc-2")
  join_presence(channels, document_id, "s-dc-1", "{\"panel\":\"sudoku\"}")
  join_presence(channels, document_id, "s-dc-2", "{\"panel\":\"text\"}")
  drain(leaving)
  drain(survivor)

  transport.socket_disconnected(channels, "s-dc-1")

  let diff = payload_of(next(survivor, "presence_diff"))
  side(diff, "joins") |> should.equal([])
  let assert [#("alice", [meta])] = side(diff, "leaves")
  meta |> string.contains("\"client_id\":\"s-dc-1\"") |> should.be_true
}

pub fn killed_channel_removes_membership_presence_and_minimum_pin_test() -> Nil {
  killed_channel_cleanup(False)
}

pub fn killed_writer_cleanup_survives_a_failed_leave_write_test() -> Nil {
  killed_channel_cleanup(True)
}

fn killed_channel_cleanup(fail_leave: Bool) -> Nil {
  let document_id = "presence-killed-channel"
  let backend = memory_store.new() |> should.be_ok
  let backend = case fail_leave {
    False -> backend
    True ->
      store.Backend(..backend, put_op: fn(topic, sequence_number, body) {
        case string.contains(body, "\"type\":\"leave\"") {
          True -> Error(Nil)
          False -> backend.put_op(topic, sequence_number, body)
        }
      })
  }
  let #(channels, document_session) =
    floodgate.start_with_backend(tenant, secret, backend) |> should.be_ok
  let topic = store.topic(tenant, document_id)
  let leaving = attach(channels, "killed-channel")
  let survivor = attach(channels, "surviving-channel")
  connect(
    channels,
    document_id,
    token_for(document_id, "alice"),
    "killed-channel",
  )
  let _ = next(leaving, "connect_document_success")
  let document_pid =
    session.document_owner(document_session, topic) |> should.be_ok
  let assert [channel_pid] =
    runtime.monitored_processes(document_pid) |> should.be_ok
  connect(
    channels,
    document_id,
    token_for(document_id, "bob"),
    "surviving-channel",
  )
  let _ = next(survivor, "connect_document_success")
  join_presence(channels, document_id, "killed-channel", "{}")
  join_presence(channels, document_id, "surviving-channel", "{}")
  drain(leaving)
  drain(survivor)

  process.kill(channel_pid)
  runtime.await(
    fn() {
      session.clients(document_session, topic)
      == case fail_leave {
        True -> Ok([])
        False -> Ok(["surviving-channel"])
      }
    },
    100,
  )
  let diff = payload_of(next(survivor, "presence_diff"))
  let assert [#("alice", [_])] = side(diff, "leaves")
  let ops = session.since(document_session, topic, 0) |> should.be_ok
  case fail_leave {
    True -> {
      list.length(ops) |> should.equal(2)
      session.sequence_number(document_session, topic) |> should.equal(Ok(2))
    }
    False -> {
      list.length(ops) |> should.equal(3)
      let assert Ok(#(3, leave)) = list.last(ops)
      leave |> string.contains("\"type\":\"leave\"") |> should.be_true
      session.submit(document_session, topic, "surviving-channel", 1, 3, "{}")
      |> should.equal(Ok(session.Assigned(4, 3)))
    }
  }
  transport.socket_disconnected(channels, "killed-channel")
  session.sequence_number(document_session, topic)
  |> should.equal(
    Ok(case fail_leave {
      True -> 2
      False -> 4
    }),
  )
}

pub fn registration_and_presence_worker_restart_close_old_channels_test() -> Nil {
  list.each(
    ["floodgate_registration", "floodgate_presence_worker", "beryl_presence"],
    fn(prefix) {
      let before = runtime.named_processes(prefix)
      let backend = memory_store.new() |> should.be_ok
      let #(channels, document_session) =
        floodgate.start_with_backend(tenant, secret, backend) |> should.be_ok
      let document_id = prefix <> "-restart"
      let topic = store.topic(tenant, document_id)
      let sent = attach(channels, "before-restart")
      connect(
        channels,
        document_id,
        token_for(document_id, "alice"),
        "before-restart",
      )
      let _ = next(sent, "connect_document_success")
      join_presence(channels, document_id, "before-restart", "{}")
      drain(sent)
      let old_document =
        session.document_owner(document_session, topic) |> should.be_ok
      let old_runtime = transport.runtime_pid(channels) |> should.be_ok
      let assert [worker] =
        runtime.named_processes(prefix)
        |> list.filter(fn(pid) { !list.contains(before, pid) })
      process.kill(worker)
      runtime.await(fn() { !process.is_alive(old_document) }, 100)
      runtime.await(
        fn() {
          list.length(
            runtime.named_processes(prefix)
            |> list.filter(fn(pid) {
              !list.contains(before, pid) && pid != worker
            }),
          )
          == 1
          && session.clients(document_session, topic) == Ok([])
        },
        100,
      )
      runtime.await(
        fn() {
          case transport.runtime_pid(channels) {
            Ok(pid) -> pid != old_runtime
            Error(_) -> False
          }
        },
        100,
      )
      let after = attach(channels, "after-restart")
      connect(
        channels,
        document_id,
        token_for(document_id, "bob"),
        "after-restart",
      )
      let _ = next(after, "connect_document_success")
      join_presence(channels, document_id, "after-restart", "{}")
      let snapshot = payload_of(next(after, "presence_state"))
      groups(snapshot) |> should.equal([])
      next(after, "presence_diff")
      |> string.contains("\"client_id\":\"after-restart\"")
      |> should.be_true
    },
  )
}

pub fn leave_after_worker_state_loss_still_untracks_presence_test() -> Nil {
  let diffs = process.new_subject()
  let presence_handle =
    presence.default_config("worker-leave-after-restart")
    |> presence.with_on_diff(fn(diff) { process.send(diffs, diff) })
    |> presence.start
    |> should.be_ok
  let name = presence_worker.new_name()
  let push = fn(_, _, _, _) { Nil }
  let started =
    presence_worker.start_named(name, presence_handle, push) |> should.be_ok
  let worker = presence_worker.from_name(name)
  presence_worker.join(
    worker,
    "lost-tracking",
    "document:t:d",
    "alice",
    json.object([]),
  )
  let _ = process.receive(diffs, 1000) |> should.be_ok
  let monitor = process.monitor(started.pid)
  process.unlink(started.pid)
  process.kill(started.pid)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
    |> should.be_ok
  process.demonitor_process(monitor)
  presence_worker.start_named(name, presence_handle, push) |> should.be_ok
  presence_worker.leave(worker, "lost-tracking")
  let leave = process.receive(diffs, 1000) |> should.be_ok
  presence.diff_leaves(leave, "document:t:d") |> list.length |> should.equal(1)
  presence.list(presence_handle, "document:t:d") |> should.equal(Ok([]))
}

pub fn closed_first_joiner_falls_back_to_room_presence_broadcast_test() -> Nil {
  let document_id = "presence-closed-first-target"
  let topic = store.topic(tenant, document_id)
  let backend = memory_store.new() |> should.be_ok
  store.register_tenant(backend, tenant, secret) |> should.be_ok
  let document_session = session.start_with_backend(backend) |> should.be_ok
  let registration = document_channel.new_registration()
  let registrations = runtime.named_processes("floodgate_registration")
  let #(worker, _, _) = worker_only("presence-fallback")
  let #(channels, channel_spec) =
    channel.child_spec(beryl.config(wire.phoenix_codec()), handlers: [
      document_channel.new(document_session, registration, worker, 16_777_216),
    ])
    |> should.be_ok
  static_supervisor.new(static_supervisor.OneForOne)
  |> static_supervisor.add(document_channel.registration_child_spec(
    registration,
    channels,
  ))
  |> static_supervisor.add(channel_spec)
  |> store.start_supervisor
  |> should.be_ok
  let assert [registration_pid] =
    runtime.named_processes("floodgate_registration")
    |> list.filter(fn(pid) { !list.contains(registrations, pid) })
  let first = attach(channels, "closed-first")
  let survivor = attach(channels, "fallback-survivor")
  connect(
    channels,
    document_id,
    token_for(document_id, "alice"),
    "closed-first",
  )
  let _ = next(first, "connect_document_success")
  let document_pid =
    session.document_owner(document_session, topic) |> should.be_ok
  let assert [first_pid] =
    runtime.monitored_processes(document_pid) |> should.be_ok
  connect(
    channels,
    document_id,
    token_for(document_id, "bob"),
    "fallback-survivor",
  )
  let _ = next(survivor, "connect_document_success")
  process.kill(first_pid)
  runtime.await(
    fn() {
      session.clients(document_session, topic) == Ok(["fallback-survivor"])
    },
    100,
  )
  runtime.await(
    fn() {
      case runtime.monitored_processes(registration_pid) {
        Ok(pids) -> !list.contains(pids, first_pid)
        Error(_) -> False
      }
    },
    100,
  )
  drain(survivor)
  document_channel.broadcast_presence_diff(
    registration,
    presence.diff(
      joins: [
        #(topic, [
          presence.PresenceEntry(
            "closed-first",
            "remote-marker",
            json.object([#("phx_ref", json.string("remote-ref"))]),
          ),
        ]),
      ],
      leaves: [],
    ),
  )
  next(survivor, "presence_diff")
  |> string.contains("remote-marker")
  |> should.be_true
}

/// An update queued behind a disconnect must not resurrect the presence.
///
/// Driven straight at the worker, because that is where the property lives: the
/// two commands have to be *in the mailbox together* for the ordering to mean
/// anything, and a disconnected socket cannot send the update through the
/// channel at all. Being one actor is the whole mechanism — cleanup drops the
/// tracking ref, so the update behind it finds nothing to re-track.
pub fn an_update_behind_a_disconnect_does_not_resurrect_test() -> Nil {
  let #(worker, diffs, pushes) = worker_only("race")

  presence_worker.join(
    worker,
    "sock-1",
    "document:t:d",
    "alice",
    json.object([#("panel", json.string("sudoku"))]),
  )
  let assert Ok(_state) = process.receive(pushes, 1000)
  let assert Ok(_join) = process.receive(diffs, 1000)

  presence_worker.cleanup(worker, "sock-1")
  presence_worker.update(
    worker,
    "sock-1",
    "document:t:d",
    json.object([#("panel", json.string("text"))]),
  )

  let assert Ok(leave) = process.receive(diffs, 1000)
  presence.diff_joins(leave, "document:t:d") |> should.equal([])
  presence.diff_leaves(leave, "document:t:d") |> list.length |> should.equal(1)
  // No second diff: the update found no tracking ref and re-tracked nothing.
  process.receive(diffs, 300) |> should.equal(Error(Nil))
  // It was rejected rather than silently dropped.
  let assert Ok(#(_, _, event, frame)) = process.receive(pushes, 1000)
  event |> should.equal("presence_error")
  frame |> string.contains("\"code\":\"not_joined\"") |> should.be_true
}

/// A worker wired to a presence actor of its own, with diffs and per-socket
/// pushes captured instead of broadcast. For the properties that are about
/// command ordering rather than the wire.
fn worker_only(
  label: String,
) -> #(
  process.Subject(presence_worker.Message),
  process.Subject(presence.Diff),
  process.Subject(#(String, String, String, String)),
) {
  let diffs = process.new_subject()
  let pushes = process.new_subject()
  let assert Ok(presence_handle) =
    presence.default_config(label)
    |> presence.with_on_diff(fn(diff) { process.send(diffs, diff) })
    |> presence.start
  let name = presence_worker.new_name()
  let assert Ok(_) =
    presence_worker.start_named(
      name,
      presence_handle,
      fn(socket, topic, event, payload) {
        process.send(pushes, #(socket, topic, event, json.to_string(payload)))
      },
    )
  #(presence_worker.from_name(name), diffs, pushes)
}

/// A duplicate cleanup is a no-op, not a second leave.
pub fn a_repeated_cleanup_emits_nothing_test() -> Nil {
  let #(worker, diffs, pushes) = worker_only("repeat")

  presence_worker.join(
    worker,
    "sock-1",
    "document:t:d",
    "alice",
    json.object([]),
  )
  let assert Ok(_state) = process.receive(pushes, 1000)
  let assert Ok(_join) = process.receive(diffs, 1000)

  presence_worker.cleanup(worker, "sock-1")
  let assert Ok(_leave) = process.receive(diffs, 1000)

  presence_worker.cleanup(worker, "sock-1")
  presence_worker.leave(worker, "sock-1")
  process.receive(diffs, 300) |> should.equal(Error(Nil))
}

/// Presence commands are pushes with no reply channel, so a rejection has to
/// come back as a frame of its own.
pub fn updating_without_joining_is_rejected_test() -> Nil {
  let document_id = "presence-not-joined"
  let #(channels, token) = start(document_id)
  let sent = attach(channels, "s-nj")
  connect(channels, document_id, token, "s-nj")
  drain(sent)

  route(
    channels,
    "s-nj",
    phoenix_event(document_id, "updatePresence", "{\"meta\":{\"panel\":\"x\"}}"),
  )

  let frame = next(sent, "presence_error")
  frame |> string.contains("\"code\":\"not_joined\"") |> should.be_true
}

/// Presence works on the Socket.IO endpoint too, with no transport change.
///
/// Watershed itself is Phoenix-only, so this is not a client requirement — it is
/// the check that `socketio_transport`'s catch-all really does carry an event it
/// has never heard of, in both directions. If that ever stops being true, the two
/// endpoints have diverged and this is where it shows.
pub fn presence_works_over_the_socketio_endpoint_test() -> Nil {
  let document_id = "presence-socketio"
  let topic = "document:" <> tenant <> ":" <> document_id
  let #(channels, token) = start(document_id)

  let sent = process.new_subject()
  let assert Ok(owner) = transport.runtime_pid(channels)
  let assert Ok(Nil) =
    transport.admit_socket(
      sockets: channels,
      owner: owner,
      socket_id: "s-sio-presence",
      send: fn(text) {
        process.send(sent, text)
        Ok(Nil)
      },
      send_binary: fn(_binary) { Ok(Nil) },
      codec: Some(server.server_codec()),
      seed: socket.empty_seed(),
      close: fn() { Nil },
    )
  // A Socket.IO join *is* the connect_document payload, so one frame connects.
  let assert Ok(Nil) =
    transport.route_decoded(
      channels,
      "s-sio-presence",
      codec.inbound(
        None,
        None,
        topic,
        codec.Join,
        dynamic.properties([
          #(dynamic.string("tenantId"), dynamic.string(tenant)),
          #(dynamic.string("id"), dynamic.string(document_id)),
          #(dynamic.string("token"), dynamic.string(token)),
          #(dynamic.string("mode"), dynamic.string("read")),
        ]),
      ),
    )
  let assert Ok(connected) = process.receive(sent, 1000)
  connected |> string.contains("presence_v1") |> should.be_true
  drain(sent)

  let assert Ok(Nil) =
    transport.route_decoded(
      channels,
      "s-sio-presence",
      codec.inbound(
        None,
        None,
        topic,
        codec.Event("joinPresence"),
        dynamic.properties([
          #(
            dynamic.string("meta"),
            dynamic.properties([
              #(dynamic.string("panel"), dynamic.string("sudoku")),
            ]),
          ),
        ]),
      ),
    )

  let assert Ok(state) = process.receive(sent, 1000)
  state |> string.contains("\"presence_state\"") |> should.be_true
  state |> string.contains("metas") |> should.be_false
  let assert Ok(diff) = process.receive(sent, 1000)
  diff |> string.contains("\"presence_diff\"") |> should.be_true
  diff |> string.contains("\"client_id\":\"s-sio-presence\"") |> should.be_true
  diff |> string.contains("\"panel\":\"sudoku\"") |> should.be_true
}

/// Presence must never be attributable to an unauthenticated socket: before
/// connect there is no verified user id to key it by.
pub fn joining_before_the_handshake_is_rejected_test() -> Nil {
  let document_id = "presence-unauth"
  let #(channels, token) = start(document_id)
  let sent = attach(channels, "s-unauth")
  // Phase one only: joined, but no connect_document.
  route(
    channels,
    "s-unauth",
    "[\"1\",\"1\",\"document:"
      <> tenant
      <> ":"
      <> document_id
      <> "\",\"phx_join\",{\"token\":\""
      <> token
      <> "\"}]",
  )
  drain(sent)

  join_presence(channels, document_id, "s-unauth", "{\"panel\":\"x\"}")

  let frame = next(sent, "presence_error")
  frame |> string.contains("\"code\":\"unauthenticated\"") |> should.be_true
  frame
  |> string.contains("presence requires a completed document connection")
  |> should.be_true
}
