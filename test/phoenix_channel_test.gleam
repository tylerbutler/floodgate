//// Two-phase Phoenix connect (ADR-008): a `levee-driver` socket joins with
//// only a token, then connects with the full IConnect payload and receives a
//// pushed `connect_document_success`. Drives the real Beryl runtime with
//// Phoenix V2 frames, so these cover the codec inversion and the channel.

import beryl
import beryl/channel
import beryl/socket
import beryl/transport
import beryl/wire
import beryl/wire/codec
import exception
import floodgate
import floodgate/auth
import floodgate/document_channel
import floodgate/git
import floodgate/memory_store
import floodgate/presence_worker
import floodgate/session
import floodgate/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor
import gleam/string
import gleeunit/should
import runtime_test_support as runtime
import silt/object
import summary_fixture

const secret = "phoenix-test-secret"

const tenant = "fluid"

fn token_for(document_id: String, scopes: List(String)) -> String {
  auth.mint_token(tenant, document_id, scopes, "user-1", secret, now(), 3600)
}

@external(erlang, "floodgate_ffi", "now_seconds")
fn now() -> Int

/// Start a runtime and attach a socket that captures outbound frames.
fn start_socket(
  socket_id: String,
) -> #(beryl.Sockets, session.Session, process.Subject(String)) {
  start_socket_with_backend(socket_id, memory_store.new() |> should.be_ok)
}

fn start_socket_with_backend(
  socket_id: String,
  backend: store.Backend,
) -> #(beryl.Sockets, session.Session, process.Subject(String)) {
  let assert Ok(#(channels, document_session)) =
    floodgate.start_with_backend(tenant, secret, backend)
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
      // No per-socket codec: inherit the configured Phoenix framing, exactly
      // as beryl's stock Mist transport does at /socket/websocket.
      codec: None,
      seed: socket.empty_seed(),
      close: fn() { Nil },
    )
  #(channels, document_session, sent)
}

fn route(channels: beryl.Sockets, socket_id: String, frame: String) -> Nil {
  let assert Ok(decoded) =
    codec.decode_text(transport.active_codec(channels))(frame)
  let assert Ok(Nil) = transport.route_decoded(channels, socket_id, decoded)
  Nil
}

fn phoenix_join(document_id: String, token: String) -> String {
  "[\"1\",\"1\",\"document:"
  <> tenant
  <> ":"
  <> document_id
  <> "\",\"phx_join\",{\"token\":\""
  <> token
  <> "\"}]"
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

fn connect_payload(document_id: String, token: String, mode: String) -> String {
  "{\"tenantId\":\""
  <> tenant
  <> "\",\"id\":\""
  <> document_id
  <> "\",\"token\":\""
  <> token
  <> "\",\"mode\":\""
  <> mode
  <> "\",\"client\":{},\"versions\":[\"^0.4.0\"]}"
}

// A Phoenix join replies ok and does not connect: no connected response is
// pushed until the client sends connect_document.
pub fn phoenix_join_replies_ok_without_connecting_test() -> Nil {
  let document_id = "phx-join"
  let #(channels, _session, sent) = start_socket("s-join")
  route(
    channels,
    "s-join",
    phoenix_join(document_id, token_for(document_id, ["doc:read"])),
  )

  let assert Ok(reply) = process.receive(sent, 1000)
  reply |> string.contains("phx_reply") |> should.be_true
  reply |> string.contains("\"status\":\"ok\"") |> should.be_true
  reply |> string.contains("clientId") |> should.be_false
}

// Phase two: connect_document produces a pushed connect_document_success
// (not a phx_reply), which is what levee-driver listens for.
pub fn connect_document_pushes_success_test() -> Nil {
  let document_id = "phx-connect"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let #(channels, _session, sent) = start_socket("s-connect")

  route(channels, "s-connect", phoenix_join(document_id, token))
  let assert Ok(_join_reply) = process.receive(sent, 1000)

  route(
    channels,
    "s-connect",
    phoenix_event(
      document_id,
      "connect_document",
      connect_payload(document_id, token, "write"),
    ),
  )
  let assert Ok(push) = process.receive(sent, 1000)
  push |> string.contains("connect_document_success") |> should.be_true
  push |> string.contains("\"clientId\":\"s-connect\"") |> should.be_true
  push |> string.contains("\"mode\":\"write\"") |> should.be_true
}

// A bad token is rejected at join time — floodgate is stricter than levee,
// which only parses the topic at join.
pub fn phoenix_join_rejects_bad_token_test() -> Nil {
  let document_id = "phx-bad-token"
  let #(channels, _session, sent) = start_socket("s-bad")
  route(channels, "s-bad", phoenix_join(document_id, "not-a-token"))

  let assert Ok(reply) = process.receive(sent, 1000)
  reply |> string.contains("\"status\":\"error\"") |> should.be_true
  reply |> string.contains("unauthorized") |> should.be_true
}

// A topic outside the configured tenant never reaches the session.
pub fn phoenix_join_rejects_foreign_tenant_test() -> Nil {
  let document_id = "phx-foreign"
  let #(channels, _session, sent) = start_socket("s-foreign")
  route(
    channels,
    "s-foreign",
    "[\"1\",\"1\",\"document:other:"
      <> document_id
      <> "\",\"phx_join\",{\"token\":\"x\"}]",
  )

  let assert Ok(reply) = process.receive(sent, 1000)
  reply |> string.contains("\"status\":\"error\"") |> should.be_true
  reply |> string.contains("invalid_topic") |> should.be_true
}

// Events that need session membership are refused until connect runs.
pub fn submit_op_before_connect_is_nacked_test() -> Nil {
  let document_id = "phx-early-op"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let #(channels, _session, sent) = start_socket("s-early")

  route(channels, "s-early", phoenix_join(document_id, token))
  let assert Ok(_join_reply) = process.receive(sent, 1000)

  route(
    channels,
    "s-early",
    phoenix_event(
      document_id,
      "submitOp",
      "{\"clientId\":\"s-early\",\"messageBatches\":[[]]}",
    ),
  )
  let assert Ok(push) = process.receive(sent, 1000)
  push |> string.contains("nack") |> should.be_true
  push |> string.contains("Client not connected") |> should.be_true
}

// Only the server writes join, leave, and summary results. A client-sent
// `join` has no `data`, and Fluid's protocol handler throws while parsing it,
// so storing one would break every later load of the document.
pub fn server_only_op_types_are_nacked_and_not_stored_test() -> Nil {
  let document_id = "phx-server-only-types"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let #(channels, document_session, sent) = start_socket("s-reserved")
  connect(channels, document_id, token, "s-reserved")
  let assert Ok(_) = collect_until(sent, "connect_document_success")
  let topic = store.topic(tenant, document_id)
  let assert Ok(stored_before) = session.since(document_session, topic, 0)

  list.each(
    ["join", "leave", "summaryAck", "summaryNack", "noClient", "control"],
    fn(kind) {
      let payload =
        json.object([
          #("clientId", json.string("s-reserved")),
          #(
            "messageBatches",
            json.preprocessed_array([
              json.preprocessed_array([
                json.object([
                  #("clientSequenceNumber", json.int(1)),
                  #("referenceSequenceNumber", json.int(1)),
                  #("type", json.string(kind)),
                  #("contents", json.null()),
                ]),
              ]),
            ]),
          ),
        ])
      route(
        channels,
        "s-reserved",
        phoenix_event(document_id, "submitOp", json.to_string(payload)),
      )
      let assert Ok(nack) = collect_until(sent, "\"nack\"")
      nack |> string.contains("Invalid message type") |> should.be_true
    },
  )

  session.since(document_session, topic, 0) |> should.equal(Ok(stored_before))
}

// The Socket.IO path is unchanged: its join payload is the connect payload, so
// the connected response comes back in the join reply itself.
pub fn socketio_style_join_stays_single_phase_test() -> Nil {
  let document_id = "sio-join"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let #(channels, _session, sent) = start_socket("s-sio")

  route(
    channels,
    "s-sio",
    "[\"1\",\"1\",\"document:"
      <> tenant
      <> ":"
      <> document_id
      <> "\",\"phx_join\","
      <> connect_payload(document_id, token, "write")
      <> "]",
  )

  let assert Ok(reply) = process.receive(sent, 1000)
  reply |> string.contains("\"status\":\"ok\"") |> should.be_true
  reply |> string.contains("\"clientId\":\"s-sio\"") |> should.be_true
}

// levee-driver's signal shape reaches the topic; floodgate previously dropped
// contentBatches entirely, which broke presence.
pub fn content_batches_signals_are_broadcast_test() -> Nil {
  let document_id = "phx-signal"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let #(channels, _session, sent) = start_socket("s-signal")

  route(channels, "s-signal", phoenix_join(document_id, token))
  let assert Ok(_join_reply) = process.receive(sent, 1000)
  route(
    channels,
    "s-signal",
    phoenix_event(
      document_id,
      "connect_document",
      connect_payload(document_id, token, "write"),
    ),
  )
  let assert Ok(_connected) = process.receive(sent, 1000)

  route(
    channels,
    "s-signal",
    phoenix_event(
      document_id,
      "submitSignal",
      "{\"clientId\":\"s-signal\",\"contentBatches\":[[{\"content\":\"ping\"}]]}",
    ),
  )
  let assert Ok(signal) = process.receive(sent, 1000)
  signal |> string.contains("\"signal\"") |> should.be_true
  signal |> string.contains("ping") |> should.be_true
}

/// A signal carrying `targetClientId` must reach only that client.
///
/// `spillway/session_logic.determine_signal_recipients` — the same function
/// levee's `Bridge.determine_signal_recipients` calls — was fully implemented and
/// entirely unused here: floodgate parsed the targeting fields and then
/// broadcast to the whole topic anyway, because it had no handle to push to a
/// single socket with. This is the divergence from levee that ADR-008 recorded as
/// deferred.
pub fn targeted_signal_reaches_only_its_target_test() -> Nil {
  let document_id = "phx-signal-target"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let assert Ok(#(channels, _session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })

  let sender = attach(channels, "s-tgt-sender")
  let target = attach(channels, "s-tgt-target")
  let bystander = attach(channels, "s-tgt-bystander")
  connect(channels, document_id, token, "s-tgt-sender")
  connect(channels, document_id, token, "s-tgt-target")
  connect(channels, document_id, token, "s-tgt-bystander")

  // Joins fan out to peers; clear that traffic before observing the signal.
  drain(sender)
  drain(target)
  drain(bystander)

  route(
    channels,
    "s-tgt-sender",
    phoenix_event(
      document_id,
      "submitSignal",
      "{\"clientId\":\"s-tgt-sender\",\"contentBatches\":[[{\"content\":\"psst\","
        <> "\"targetClientId\":\"s-tgt-target\"}]]}",
    ),
  )

  let assert Ok(signal) = process.receive(target, 1000)
  signal |> string.contains("\"signal\"") |> should.be_true
  signal |> string.contains("psst") |> should.be_true
  // The client id is the beryl socket id, which is what makes addressing a
  // recipient possible at all.
  signal |> string.contains("s-tgt-sender") |> should.be_true

  process.receive(bystander, 200) |> should.equal(Error(Nil))
  // Nor does the sender receive its own signal back.
  process.receive(sender, 200) |> should.equal(Error(Nil))
}

/// An untargeted signal still goes to the whole topic, via the cheaper broadcast
/// path rather than one message per recipient.
pub fn untargeted_signal_still_reaches_every_peer_test() -> Nil {
  let document_id = "phx-signal-broadcast"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let assert Ok(#(channels, _session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })

  let sender = attach(channels, "s-bc-sender")
  let first = attach(channels, "s-bc-first")
  let second = attach(channels, "s-bc-second")
  connect(channels, document_id, token, "s-bc-sender")
  connect(channels, document_id, token, "s-bc-first")
  connect(channels, document_id, token, "s-bc-second")
  drain(sender)
  drain(first)
  drain(second)

  route(
    channels,
    "s-bc-sender",
    phoenix_event(
      document_id,
      "submitSignal",
      "{\"clientId\":\"s-bc-sender\",\"contentBatches\":[[{\"content\":\"hello\"}]]}",
    ),
  )

  let assert Ok(to_first) = process.receive(first, 1000)
  to_first |> string.contains("hello") |> should.be_true
  let assert Ok(to_second) = process.receive(second, 1000)
  to_second |> string.contains("hello") |> should.be_true
}

pub fn recovered_membership_is_broadcast_before_the_new_join_test() -> Nil {
  let document_id = "phx-membership-recovery"
  let topic = store.topic(tenant, document_id)
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let assert Ok(#(channels, document_session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })

  let old = attach(channels, "s-old")
  let fresh = attach(channels, "s-fresh")
  connect(channels, document_id, token, "s-old")
  drain(old)
  drain(fresh)

  let assert Ok(pid) = session.document_owner(document_session, topic)
  process.kill(pid)

  route(channels, "s-fresh", phoenix_join(document_id, token))
  let assert Ok(_join_reply) = process.receive(fresh, 1000)
  route(
    channels,
    "s-fresh",
    phoenix_event(
      document_id,
      "connect_document",
      connect_payload(document_id, token, "write"),
    ),
  )

  let assert Ok(recovery) = process.receive(old, 1000)
  recovery |> string.contains("leave") |> should.be_true
  recovery |> string.contains("s-old") |> should.be_true

  let assert Ok(new_join) = process.receive(old, 1000)
  new_join |> string.contains("join") |> should.be_true
  new_join |> string.contains("s-fresh") |> should.be_true

  let assert Ok(connected) = process.receive(fresh, 1000)
  connected |> string.contains("connect_document_success") |> should.be_true
  connected |> string.contains("leave") |> should.be_true
  // `broadcast_from` excludes the fresh socket because the same operations are
  // already in its atomic connect snapshot.
  process.receive(fresh, 200) |> should.equal(Error(Nil))
}

/// Attach a frame-capturing socket to an existing runtime, so several clients
/// can share one socket runtime and one document.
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

/// Both phases of a Phoenix connect.
fn connect(
  channels: beryl.Sockets,
  document_id: String,
  token: String,
  socket_id: String,
) -> Nil {
  route(channels, socket_id, phoenix_join(document_id, token))
  route(
    channels,
    socket_id,
    phoenix_event(
      document_id,
      "connect_document",
      connect_payload(document_id, token, "write"),
    ),
  )
}

/// Discard already-queued frames, so a later `receive` observes only what the
/// assertion is about.
fn drain(sent: process.Subject(String)) -> Nil {
  case process.receive(sent, 200) {
    Ok(_) -> drain(sent)
    Error(Nil) -> Nil
  }
}

// noop advances the client's reference sequence number so the minimum
// sequence number can move for an otherwise idle client.
pub fn noop_advances_minimum_sequence_number_test() -> Nil {
  let topic = "document:fluid:noop-msn"
  let document_session = {
    session.start_with_backend({ memory_store.new() |> should.be_ok })
    |> should.be_ok
  }
  let assert session.Connected(_, _, _, _, _, _, [], session.Writer(_, _)) = {
    session.connect(document_session, topic, "c1", session.Write, "{}", "{}", 0)
    |> should.be_ok
  }

  let assert session.MessageAssigned(_, minimum_sequence_number_before, _) = {
    session.submit_message(
      document_session,
      topic,
      "c1",
      1,
      0,
      fn(sequence_number, minimum_sequence_number) {
        "op-"
        <> int.to_string(sequence_number)
        <> "-"
        <> int.to_string(minimum_sequence_number)
      },
    )
    |> should.be_ok
  }

  session.update_client_reference_sequence_number(
    document_session,
    topic,
    "c1",
    2,
  )

  // The follow-up op still references 0, so any advance in the minimum
  // sequence number can only have come from the noop.
  let assert session.MessageAssigned(_, minimum_sequence_number_after, _) = {
    session.submit_message(
      document_session,
      topic,
      "c1",
      2,
      0,
      fn(sequence_number, minimum_sequence_number) {
        "op-"
        <> int.to_string(sequence_number)
        <> "-"
        <> int.to_string(minimum_sequence_number)
      },
    )
    |> should.be_ok
  }
  minimum_sequence_number_before |> should.equal(0)
  minimum_sequence_number_after |> should.equal(2)
}

/// `@fluidframework/container-loader`'s audience asserts that a client it
/// already holds and the one carried by that client's sequenced join op
/// serialize to the identical string (assert 0x4b2, "new client has different
/// payload from existing one"). `initialClients` is rebuilt from the roster,
/// which stores each client as a string and so round-trips through an Erlang
/// map — and maps do not preserve key order — while the join op's payload is
/// built directly. Normalizing every client payload through the same
/// round-trip is what makes the two agree, so that normalization has to be
/// idempotent.
pub fn client_payload_survives_roster_round_trip_test() -> Nil {
  let client =
    document_channel.normalize_client_json(
      json.object([
        #("mode", json.string("write")),
        #(
          "details",
          json.object([
            #("capabilities", json.object([#("interactive", json.bool(True))])),
          ]),
        ),
        #("permission", json.preprocessed_array([])),
        #("scopes", json.array(["doc:read", "doc:write"], json.string)),
        #(
          "user",
          json.object([
            #("id", json.string("u1")),
            #("name", json.string("User One")),
          ]),
        ),
      ]),
    )

  // Storing the client and rebuilding it — what initialClients does — must not
  // change a single byte.
  document_channel.normalize_client_json(client)
  |> json.to_string
  |> should.equal(json.to_string(client))
}

/// Levee's `Session.client_join/2` stores `connect_msg["client"]` verbatim and
/// serves it back in both `initialClients` and the sequenced join op. The Fluid
/// container adds its *own* `IClient` to the audience from the object it sent,
/// so a server that rebuilds the record from `mode` + token claims hands the
/// audience two different payloads for one client id and trips assert 0x4b2
/// ("new client has different payload from existing one"). Fields the server
/// does not model — `details.environment` above all — are exactly what differ.
pub fn client_payload_echoes_the_clients_own_record_test() -> Nil {
  let supplied =
    "{\"mode\":\"write\",\"details\":{\"capabilities\":{\"interactive\":true},"
    <> "\"environment\":\"loaderVersion:2.81.1\"},\"permission\":[],"
    <> "\"scopes\":[\"doc:read\"],\"user\":{\"id\":\"u1\"}}"
  let assert Ok(payload) =
    json.parse("{\"client\":" <> supplied <> "}", decode.dynamic)
  let assert Ok(sent) = json.parse(supplied, decode.dynamic)

  let assert Some(echoed) = document_channel.supplied_client_json(payload)
  json.to_string(echoed)
  |> should.equal(
    json.to_string(
      document_channel.normalize_client_json(document_channel.dynamic_to_json(
        sent,
      )),
    ),
  )
  // The field the server has no model for is the one that must survive.
  json.to_string(echoed) |> string.contains("environment") |> should.be_true
}

/// A Phoenix `phx_join` carries only a token, so there is nothing to echo and
/// the server-built record remains the fallback.
pub fn supplied_client_json_absent_when_not_sent_test() -> Nil {
  let assert Ok(payload) = json.parse("{\"mode\":\"write\"}", decode.dynamic)
  document_channel.supplied_client_json(payload) |> should.equal(None)
}

// ─────────────────────────────────────────────────────────────────────────────
// Dynamic multi-tenancy — a tenant registered *after* the runtime has already
// started, with its own server-generated secrets, joins and connects exactly
// like the tenant seeded from FLOODGATE_TENANT_ID/FLOODGATE_JWT_SECRET. No
// restart is needed: `document_channel.authorize_topic_token` resolves the
// topic's tenant against `session.storage(document_session)` on every join, so a tenant
// created between two requests is visible on the very next one.
// ─────────────────────────────────────────────────────────────────────────────

fn join_frame(topic: String, token: String) -> String {
  "[\"1\",\"1\",\""
  <> topic
  <> "\",\"phx_join\",{\"token\":\""
  <> token
  <> "\"}]"
}

fn event_frame(topic: String, event: String, payload: String) -> String {
  "[\"1\",\"2\",\"" <> topic <> "\",\"" <> event <> "\"," <> payload <> "]"
}

fn tenant_scoped_connect_payload(
  tenant_id: String,
  document_id: String,
  token: String,
  mode: String,
) -> String {
  "{\"tenantId\":\""
  <> tenant_id
  <> "\",\"id\":\""
  <> document_id
  <> "\",\"token\":\""
  <> token
  <> "\",\"mode\":\""
  <> mode
  <> "\",\"client\":{},\"versions\":[\"^0.4.0\"]}"
}

pub fn phoenix_join_accepts_dynamically_registered_tenant_test() -> Nil {
  let document_id = "phx-dynamic-tenant"
  let assert Ok(#(channels, document_session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })
  let acme = {
    store.create_tenant(session.storage(document_session), "Acme Co")
    |> should.be_ok
  }
  let topic = "document:" <> acme.id <> ":" <> document_id
  let token =
    auth.mint_token(
      acme.id,
      document_id,
      ["doc:read", "doc:write"],
      "user-1",
      acme.secret1,
      now(),
      3600,
    )
  let sent = attach(channels, "s-dyn")

  route(channels, "s-dyn", join_frame(topic, token))
  let assert Ok(join_reply) = process.receive(sent, 1000)
  join_reply |> string.contains("\"status\":\"ok\"") |> should.be_true

  route(
    channels,
    "s-dyn",
    event_frame(
      topic,
      "connect_document",
      tenant_scoped_connect_payload(acme.id, document_id, token, "write"),
    ),
  )
  let assert Ok(push) = process.receive(sent, 1000)
  push |> string.contains("connect_document_success") |> should.be_true
}

/// A token that authenticates fine for the tenant it was minted for is
/// rejected outright against a *different*, also-registered tenant, because
/// verification is scoped to the secrets of the tenant named in the topic —
/// never the token's own claimed tenant.
pub fn phoenix_join_rejects_cross_tenant_token_test() -> Nil {
  let document_id = "phx-cross-tenant"
  let assert Ok(#(channels, document_session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })
  let storage = session.storage(document_session)
  let acme = {
    store.create_tenant(storage, "Acme Co") |> should.be_ok
  }
  let widgets = {
    store.create_tenant(storage, "Widgets Inc") |> should.be_ok
  }
  let token =
    auth.mint_token(
      acme.id,
      document_id,
      ["doc:read", "doc:write"],
      "user-1",
      acme.secret1,
      now(),
      3600,
    )
  let sent = attach(channels, "s-xtenant")

  route(
    channels,
    "s-xtenant",
    join_frame("document:" <> widgets.id <> ":" <> document_id, token),
  )

  let assert Ok(reply) = process.receive(sent, 1000)
  reply |> string.contains("\"status\":\"error\"") |> should.be_true
  reply |> string.contains("unauthorized") |> should.be_true
}

/// Both secret slots verify; rotating one leaves the other's tokens valid and
/// invalidates only tokens signed with the slot that changed.
pub fn phoenix_join_honours_secret_rotation_test() -> Nil {
  let document_id = "phx-rotation"
  let assert Ok(#(channels, document_session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })
  let storage = session.storage(document_session)
  let rotating = {
    store.create_tenant(storage, "Rotating Co") |> should.be_ok
  }
  let topic = "document:" <> rotating.id <> ":" <> document_id
  let old_secret1 = rotating.secret1

  let token_secret2 =
    auth.mint_token(
      rotating.id,
      document_id,
      ["doc:read"],
      "user-1",
      rotating.secret2,
      now(),
      3600,
    )
  let sent_before = attach(channels, "s-rot-before")
  route(channels, "s-rot-before", join_frame(topic, token_secret2))
  let assert Ok(reply_before) = process.receive(sent_before, 1000)
  reply_before |> string.contains("\"status\":\"ok\"") |> should.be_true

  let assert Ok(_) =
    store.regenerate_tenant_secret(storage, rotating.id, store.Slot1)

  // The old secret1 no longer verifies anything.
  let stale_token =
    auth.mint_token(
      rotating.id,
      document_id,
      ["doc:read"],
      "user-1",
      old_secret1,
      now(),
      3600,
    )
  let sent_stale = attach(channels, "s-rot-stale")
  route(channels, "s-rot-stale", join_frame(topic, stale_token))
  let assert Ok(reply_stale) = process.receive(sent_stale, 1000)
  reply_stale |> string.contains("\"status\":\"error\"") |> should.be_true

  // secret2 was never touched by the rotation, so it still verifies.
  let sent_after = attach(channels, "s-rot-after")
  route(channels, "s-rot-after", join_frame(topic, token_secret2))
  let assert Ok(reply_after) = process.receive(sent_after, 1000)
  reply_after |> string.contains("\"status\":\"ok\"") |> should.be_true
}

/// Routerlicious announces a write client's arrival with a room join signal as
/// well as the sequenced join op. Fluid 1.4.0 builds its audience from
/// `initialSignals` plus join/leave signals only — never from the quorum — and
/// always loads in write mode, so without this it never sees itself or a peer.
pub fn write_mode_join_is_announced_as_a_signal_test() -> Nil {
  let document_id = "phx-join-signal"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let assert Ok(#(channels, _session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })

  let first = attach(channels, "s-js-first")
  connect(channels, document_id, token, "s-js-first")
  drain(first)

  let second = attach(channels, "s-js-second")
  connect(channels, document_id, token, "s-js-second")

  // The joining socket cannot be broadcast to yet, so its own join arrives in
  // the connected response instead.
  let assert Ok(connected) = collect_until(second, "connect_document_success")
  connected |> string.contains("initialSignals") |> should.be_true
  connected |> string.contains("\\\"type\\\":\\\"join\\\"") |> should.be_true
  connected |> string.contains("s-js-second") |> should.be_true

  // The peer learns about it over the wire.
  let assert Ok(join_signal) = collect_until(first, "\\\"type\\\":\\\"join\\\"")
  join_signal |> string.contains("\"signal\"") |> should.be_true
  join_signal |> string.contains("s-js-second") |> should.be_true
}

/// The mirror image: a write client's departure is announced as a leave signal,
/// not only as the sequenced leave op.
pub fn write_mode_leave_is_announced_as_a_signal_test() -> Nil {
  let document_id = "phx-leave-signal"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let assert Ok(#(channels, _session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })

  let first = attach(channels, "s-ls-first")
  connect(channels, document_id, token, "s-ls-first")
  let second = attach(channels, "s-ls-second")
  connect(channels, document_id, token, "s-ls-second")
  drain(first)
  drain(second)

  transport.socket_disconnected(channels, "s-ls-second")

  let assert Ok(leave_signal) =
    collect_until(first, "\\\"type\\\":\\\"leave\\\"")
  leave_signal |> string.contains("\"signal\"") |> should.be_true
  leave_signal |> string.contains("s-ls-second") |> should.be_true
}

/// Every driver that predates the `submit_signals_v2` feature — Fluid 1.4.0,
/// 2.0.0-internal.5.4.2 and 2.0.9 among them — sends a *batch of contents* per
/// entry rather than an `ISentSignalMessage`. Floodgate used to fail to decode
/// the nested array and silently drop the signal, so not even the sender's own
/// echo came back.
pub fn legacy_signal_batches_reach_every_client_including_the_sender_test() -> Nil {
  let document_id = "phx-signal-v1"
  let token = token_for(document_id, ["doc:read", "doc:write"])
  let assert Ok(#(channels, _session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })

  let sender = attach(channels, "s-v1-sender")
  let peer = attach(channels, "s-v1-peer")
  connect(channels, document_id, token, "s-v1-sender")
  connect(channels, document_id, token, "s-v1-peer")
  drain(sender)
  drain(peer)

  route(
    channels,
    "s-v1-sender",
    phoenix_event(
      document_id,
      "submitSignal",
      "{\"clientId\":\"s-v1-sender\",\"signals\":[[\"{\\\"type\\\":\\\"ping\\\"}\"]]}",
    ),
  )

  // The content relays verbatim — it is an opaque JSON string the client
  // stringified, and the client parses it back on receipt.
  let assert Ok(to_peer) = collect_until(peer, "\\\"type\\\":\\\"ping\\\"")
  to_peer |> string.contains("\"signal\"") |> should.be_true
  to_peer |> string.contains("s-v1-sender") |> should.be_true
  let assert Ok(_) = collect_until(sender, "\\\"type\\\":\\\"ping\\\"")
  Nil
}

/// Read the frames a socket has queued until one contains `needle`.
fn collect_until(
  sent: process.Subject(String),
  needle: String,
) -> Result(String, Nil) {
  case process.receive(sent, 1000) {
    Ok(frame) ->
      case string.contains(frame, needle) {
        True -> Ok(frame)
        False -> collect_until(sent, needle)
      }
    Error(Nil) -> Error(Nil)
  }
}

/// A summary's `.protocol/attributes` must record the minimum sequence number
/// as of the summary's *reference* sequence number, which is the minimum sequence number carried by
/// the last op at or before it — not the document's minimum sequence number when the summarize op
/// was sequenced. Recording the later value hands a loading container a
/// starting minimum sequence number ahead of the ops it then reads, and the client rejects the
/// first of those with "Invalid MinimumSequenceNumber from service".
pub fn protocol_attributes_use_the_minimum_sequence_number_at_the_reference_sequence_number_test() -> Nil {
  let history = [
    #(1, "{\"sequenceNumber\":1,\"minimumSequenceNumber\":0,\"type\":\"join\"}"),
    #(2, "{\"sequenceNumber\":2,\"minimumSequenceNumber\":0,\"type\":\"join\"}"),
    #(3, "{\"sequenceNumber\":3,\"minimumSequenceNumber\":1,\"type\":\"op\"}"),
    #(4, "{\"sequenceNumber\":4,\"minimumSequenceNumber\":2,\"type\":\"op\"}"),
  ]

  document_channel.protocol_minimum_sequence_number(history, 2)
  |> should.equal(0)
  document_channel.protocol_minimum_sequence_number(history, 3)
  |> should.equal(1)
  document_channel.protocol_minimum_sequence_number(history, 4)
  |> should.equal(2)
  // Nothing sequenced yet, and unparseable entries, both fall back to zero
  // rather than inventing a minimum the ops cannot support.
  document_channel.protocol_minimum_sequence_number(history, 0)
  |> should.equal(0)
  document_channel.protocol_minimum_sequence_number([#(1, "not json")], 1)
  |> should.equal(0)
}

pub fn summary_proposals_validate_published_head_and_tree_kind_test() -> Nil {
  list.each([False, True], fn(serialized) {
    list.each(
      [
        "first",
        "child",
        "child_without_mode",
        "parents",
        "multiple",
        "head",
        "missing",
        "blob",
        "commit",
      ],
      fn(kind) {
        let document_id =
          "summary-"
          <> kind
          <> case serialized {
            True -> "-string"
            False -> "-object"
          }
        let #(channels, document_session, sent) = start_socket(document_id)
        let storage = session.storage(document_session)
        let topic = store.topic(tenant, document_id)
        let tree = case kind {
          "child_without_mode" ->
            summary_fixture.tree_without_mode(storage, topic, document_id)
          _ -> summary_fixture.tree(storage, topic, document_id)
        }
        let parent = summary_fixture.commit(storage, topic, tree, [], "initial")
        let head = case kind {
          "first" -> ""
          _ -> {
            {
              session.initialize_summary(document_session, topic, parent, 0)
              |> should.be_ok
            }
            parent
          }
        }
        connect(
          channels,
          document_id,
          token_for(document_id, ["doc:read", "doc:write", "summary:write"]),
          document_id,
        )
        let assert Ok(_) = collect_until(sent, "connect_document_success")
        let handle = case kind {
          "missing" -> "missing-tree"
          "commit" -> parent
          "blob" -> {
            let assert Ok(sha) =
              git.create(storage, topic, "blobs", "{\"content\":\"blob\"}")
            sha
          }
          _ -> tree
        }
        let contents =
          json.object([
            #("handle", json.string(handle)),
            #(
              "head",
              json.string(case kind {
                "head" -> tree
                _ -> head
              }),
            ),
            #(
              "parents",
              json.array(
                case kind {
                  "first" | "parents" -> []
                  "multiple" -> [parent, parent]
                  _ -> [parent]
                },
                json.string,
              ),
            ),
            #("message", json.string("proposal")),
          ])
        let contents = case serialized {
          True -> json.string(json.to_string(contents))
          False -> contents
        }
        submit_summary_frame(channels, document_id, document_id, 1, contents)
        let assert Ok(_) = collect_until(sent, "\"summarize\"")
        let assert Ok(#(_, response)) =
          { session.since(document_session, topic, 0) |> should.be_ok }
          |> list.last
        let assert Ok(response_type) =
          json.parse(
            response,
            decode.field("type", decode.string, decode.success),
          )
        case kind {
          "first" | "child" | "child_without_mode" -> {
            response_type |> should.equal("summaryAck")
            let assert Ok(#(sha, 2)) = session.summary(document_session, topic)
            let assert Ok(body) = git.fetch_commit(storage, topic, sha)
            let assert Ok(commit) = object.decode_commit(body)
            commit.parents
            |> should.equal(case head {
              "" -> []
              _ -> [head]
            })
          }
          _ -> {
            response_type |> should.equal("summaryNack")
            session.summary(document_session, topic)
            |> should.equal(Ok(#(parent, 0)))
          }
        }
      },
    )
  })
}

fn submit_summary_frame(
  channels: beryl.Sockets,
  document_id: String,
  client: String,
  client_sequence_number: Int,
  contents: json.Json,
) -> Nil {
  let payload =
    json.object([
      #("clientId", json.string(client)),
      #(
        "messageBatches",
        json.preprocessed_array([
          json.preprocessed_array([
            json.object([
              #("clientSequenceNumber", json.int(client_sequence_number)),
              #("referenceSequenceNumber", json.int(0)),
              #("type", json.string("summarize")),
              #("contents", contents),
            ]),
          ]),
        ]),
      ),
    ])
  route(
    channels,
    client,
    phoenix_event(document_id, "submitOp", json.to_string(payload)),
  )
}

pub fn competing_summaries_publish_only_one_child_then_retry_test() -> Nil {
  let document_id = "summary-race"
  let #(channels, document_session, first) = start_socket("summary-a")
  let storage = session.storage(document_session)
  let topic = store.topic(tenant, document_id)
  let tree = summary_fixture.tree(storage, topic, "base")
  let head = summary_fixture.commit(storage, topic, tree, [], "initial")
  {
    session.initialize_summary(document_session, topic, head, 0) |> should.be_ok
  }
  let token = token_for(document_id, ["doc:read", "doc:write", "summary:write"])
  connect(channels, document_id, token, "summary-a")
  let assert Ok(_) = collect_until(first, "connect_document_success")
  let second = attach(channels, "summary-b")
  connect(channels, document_id, token, "summary-b")
  let assert Ok(_) = collect_until(second, "connect_document_success")
  submit_summary_frame(
    channels,
    document_id,
    "summary-a",
    1,
    summary_fixture.contents(tree, head),
  )
  let assert Ok(_) = collect_until(first, "\"summaryAck\"")
  let assert Ok(#(a, _)) = session.summary(document_session, topic)
  submit_summary_frame(
    channels,
    document_id,
    "summary-b",
    1,
    summary_fixture.contents(tree, head),
  )
  let assert Ok(_) = collect_until(second, "\"summaryNack\"")
  session.summary(document_session, topic) |> should.equal(Ok(#(a, 3)))
  submit_summary_frame(
    channels,
    document_id,
    "summary-b",
    2,
    summary_fixture.contents(tree, a),
  )
  let assert Ok(_) = collect_until(second, "\"summaryAck\"")
  let assert Ok(#(b, _)) = session.summary(document_session, topic)
  let assert Ok(body_b) = git.fetch_commit(storage, topic, b)
  let assert Ok(commit_b) = object.decode_commit(body_b)
  commit_b.parents |> should.equal([a])
  let assert Ok(body_a) = git.fetch_commit(storage, topic, a)
  let assert Ok(commit_a) = object.decode_commit(body_a)
  commit_a.parents |> should.equal([head])
}

pub fn summary_completed_after_deadline_reaches_both_clients_once_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let entered = process.new_subject()
  let writes = process.new_subject()
  let blocked =
    store.Backend(..backend, put_summary: fn(topic, sha, sequence_number) {
      let release = process.new_subject()
      process.send(entered, release)
      process.receive(release, session.call_timeout_ms + 5000)
      |> should.equal(Ok(Nil))
      process.send(writes, Nil)
      backend.put_summary(topic, sha, sequence_number)
    })
  let document_id = "late-summary"
  let #(channels, document_session, first) =
    start_socket_with_backend("late-a", blocked)
  let topic = store.topic(tenant, document_id)
  let tree = summary_fixture.tree(backend, topic, "late")
  let token = token_for(document_id, ["doc:read", "doc:write", "summary:write"])
  connect(channels, document_id, token, "late-a")
  collect_until(first, "connect_document_success") |> should.be_ok
  let second = attach(channels, "late-b")
  connect(channels, document_id, token, "late-b")
  collect_until(second, "connect_document_success") |> should.be_ok
  drain(first)
  drain(second)
  submit_summary_frame(
    channels,
    document_id,
    "late-a",
    1,
    summary_fixture.contents(tree, ""),
  )
  let release = process.receive(entered, 1000) |> should.be_ok
  route(
    channels,
    "late-b",
    phoenix_event(
      document_id,
      "submitOp",
      "{\"clientId\":\"late-b\",\"messageBatches\":[[{\"clientSequenceNumber\":1,\"referenceSequenceNumber\":2,\"type\":\"op\",\"contents\":{}}]]}",
    ),
  )
  let nack =
    process.receive(first, session.call_timeout_ms + 2000) |> should.be_ok
  nack |> string.contains("\"nack\"") |> should.be_true
  nack |> string.contains("503") |> should.be_true
  let peer_nack = process.receive(second, 2000) |> should.be_ok
  peer_nack |> string.contains("\"nack\"") |> should.be_true
  peer_nack |> string.contains("503") |> should.be_true
  process.send(release, Nil)
  let first_summary = collect_until(first, "\"summaryAck\"") |> should.be_ok
  let second_summary = collect_until(second, "\"summaryAck\"") |> should.be_ok
  wire_sequences(first_summary) |> should.equal([3, 4])
  wire_sequences(second_summary) |> should.equal([3, 4])
  wire_sequences(collect_until(first, "\"op\"") |> should.be_ok)
  |> should.equal([5])
  wire_sequences(collect_until(second, "\"op\"") |> should.be_ok)
  |> should.equal([5])
  session.sequence_number(document_session, topic) |> should.equal(Ok(5))
  let durable = session.since(document_session, topic, 2) |> should.be_ok
  list.map(durable, fn(op) { op.0 }) |> should.equal([3, 4, 5])
  let assert #(sha, 3) =
    session.summary(document_session, topic) |> should.be_ok
  git.fetch_commit(backend, topic, sha) |> should.be_ok
  process.receive(writes, 0) |> should.equal(Ok(Nil))
  process.receive(writes, 0) |> should.equal(Error(Nil))

  route(
    channels,
    "late-a",
    phoenix_event(
      document_id,
      "submitOp",
      "{\"clientId\":\"late-a\",\"messageBatches\":[[{\"clientSequenceNumber\":2,\"referenceSequenceNumber\":4,\"type\":\"op\",\"contents\":{}}]]}",
    ),
  )
  wire_sequences(collect_until(first, "\"op\"") |> should.be_ok)
  |> should.equal([6])
  wire_sequences(collect_until(second, "\"op\"") |> should.be_ok)
  |> should.equal([6])
  session.since(document_session, topic, 2)
  |> should.be_ok
  |> list.map(fn(op) { op.0 })
  |> should.equal([3, 4, 5, 6])
  process.receive(first, 100) |> should.equal(Error(Nil))
  process.receive(second, 100) |> should.equal(Error(Nil))
}

pub fn mixed_summary_and_normal_ops_keep_delivery_order_test() -> Nil {
  let document_id = "mixed-summary-ops"
  let #(channels, document_session, first) = start_socket("mixed-a")
  let token = token_for(document_id, ["doc:read", "doc:write", "summary:write"])
  connect(channels, document_id, token, "mixed-a")
  collect_until(first, "connect_document_success") |> should.be_ok
  let second = attach(channels, "mixed-b")
  connect(channels, document_id, token, "mixed-b")
  collect_until(second, "connect_document_success") |> should.be_ok
  drain(first)
  drain(second)
  route(
    channels,
    "mixed-a",
    phoenix_event(
      document_id,
      "submitOp",
      "{\"clientId\":\"mixed-a\",\"messageBatches\":[[{\"clientSequenceNumber\":1,\"referenceSequenceNumber\":2,\"type\":\"op\",\"contents\":{}},{\"clientSequenceNumber\":2,\"referenceSequenceNumber\":2,\"type\":\"summarize\",\"contents\":{}},{\"clientSequenceNumber\":3,\"referenceSequenceNumber\":2,\"type\":\"op\",\"contents\":{}}]]}",
    ),
  )
  list.each([first, second], fn(sent) {
    wire_sequences(collect_until(sent, "\"op\"") |> should.be_ok)
    |> should.equal([3])
    wire_sequences(collect_until(sent, "\"summaryNack\"") |> should.be_ok)
    |> should.equal([4, 5])
    wire_sequences(collect_until(sent, "\"op\"") |> should.be_ok)
    |> should.equal([6])
    process.receive(sent, 100) |> should.equal(Error(Nil))
  })
  session.since(document_session, store.topic(tenant, document_id), 2)
  |> should.be_ok
  |> list.map(fn(op) { op.0 })
  |> should.equal([3, 4, 5, 6])
}

fn wire_sequences(frame: String) -> List(Int) {
  json.parse(
    frame,
    decode.at(
      [4],
      decode.list(decode.field("sequenceNumber", decode.int, decode.success)),
    ),
  )
  |> should.be_ok
}

pub fn registration_failure_does_not_replay_committed_summary_test() -> Nil {
  list.each([False, True], fn(after_enqueue) {
    let backend = memory_store.new() |> should.be_ok
    let entered = process.new_subject()
    let writes = process.new_subject()
    let controlled =
      store.Backend(..backend, put_summary: fn(topic, sha, sequence_number) {
        let release = process.new_subject()
        process.send(entered, release)
        process.receive(release, 1000) |> should.equal(Ok(Nil))
        process.send(writes, Nil)
        backend.put_summary(topic, sha, sequence_number)
      })
    store.ensure_startup_tenant(controlled, tenant, secret) |> should.be_ok
    let name = session.new_name()
    let document_session = session.from_name(name, controlled)
    let registration = document_channel.new_registration()
    let #(channels, runtime_spec) =
      channel.child_spec(beryl.config(wire.phoenix_codec()), handlers: [
        document_channel.new(
          document_session,
          registration,
          presence_worker.from_name(presence_worker.new_name()),
          floodgate.max_frame_bytes(),
        ),
      ])
      |> should.be_ok
    let root =
      static_supervisor.new(static_supervisor.OneForOne)
      |> static_supervisor.add(session.child_spec(name, controlled))
      |> static_supervisor.add(runtime_spec)
      |> static_supervisor.start
      |> should.be_ok
    use <- exception.defer(fn() {
      process.unlink(root.pid)
      process.kill(root.pid)
    })
    let registration_spec =
      document_channel.registration_child_spec(registration, channels)
    let registered = registration_spec.start() |> should.be_ok
    use <- exception.defer(fn() {
      process.unlink(registered.pid)
      case process.is_alive(registered.pid) {
        True -> process.kill(registered.pid)
        False -> Nil
      }
    })
    let sent = attach(channels, "failed-delivery")
    let document_id = "failed-delivery"
    let topic = store.topic(tenant, document_id)
    let tree = summary_fixture.tree(backend, topic, "failed-delivery")
    connect(
      channels,
      document_id,
      token_for(document_id, ["doc:read", "doc:write", "summary:write"]),
      "failed-delivery",
    )
    collect_until(sent, "connect_document_success") |> should.be_ok
    drain(sent)
    submit_summary_frame(
      channels,
      document_id,
      "failed-delivery",
      1,
      summary_fixture.contents(tree, ""),
    )
    let release = process.receive(entered, 1000) |> should.be_ok
    case after_enqueue {
      False -> {
        stop_delivery_registration(registration, registered.pid)
        process.send(release, Nil)
        session.sequence_number(document_session, topic) |> should.equal(Ok(3))
        process.receive(sent, 100) |> should.equal(Error(Nil))
      }
      True -> {
        let router = transport.runtime_pid(channels) |> should.be_ok
        runtime.suspend(router) |> should.be_true
        {
          use <- exception.defer(fn() { runtime.resume(router) })
          process.send(release, Nil)
          // The sequencing reply proves the broker already queued fan-out.
          session.sequence_number(document_session, topic)
          |> should.equal(Ok(3))
          stop_delivery_registration(registration, registered.pid)
        }
        wire_sequences(collect_until(sent, "\"summaryAck\"") |> should.be_ok)
        |> should.equal([2, 3])
        process.receive(sent, 100) |> should.equal(Error(Nil))
      }
    }
    route(
      channels,
      "failed-delivery",
      phoenix_event(document_id, "requestOps", "{\"from\":1}"),
    )
    wire_sequences(collect_until(sent, "\"summaryAck\"") |> should.be_ok)
    |> should.equal([2, 3])
    session.since(document_session, topic, 0)
    |> should.be_ok
    |> list.map(fn(op) { op.0 })
    |> should.equal([1, 2, 3])
    process.receive(writes, 0) |> should.equal(Ok(Nil))
    process.receive(writes, 0) |> should.equal(Error(Nil))
  })
}

fn stop_delivery_registration(
  registration: document_channel.Registration,
  pid: process.Pid,
) -> Nil {
  let monitor = process.monitor(pid)
  document_channel.stop_registration(registration)
  let assert Ok(process.ProcessDown(_, _, process.Normal)) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(1000)
  process.demonitor_process(monitor)
}
