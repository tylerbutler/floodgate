//// Beryl's heartbeat sweep reclaims a socket that stopped
//// heartbeating — a process that died without a clean close, or a half-open
//// connection whose peer went away while TCP stayed up.
////
//// This exercises the whole chain: no heartbeats → sweep → channel terminate →
//// session roster reclaimed → registered closer invoked.

import beryl/socket
import beryl/transport
import beryl/wire/codec.{Join}
import dewdrop/server
import floodgate
import floodgate/auth
import floodgate/memory_store
import floodgate/session
import gleam/dynamic
import gleam/erlang/process
import gleam/option.{None, Some}
import gleeunit/should

const secret = "heartbeat-test-secret"

const tenant = "fluid"

/// Short enough to sweep inside a test — the check interval beryl derives is
/// `timeout / 2`, so eviction lands within ~300 ms of the last heartbeat.
const timeout_ms = "200"

pub fn invalid_heartbeat_configuration_returns_error_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  setenv("FLOODGATE_HEARTBEAT_TIMEOUT_MS", "1")
  let outcome = floodgate.start_with_backend(tenant, secret, backend)
  setenv("FLOODGATE_HEARTBEAT_TIMEOUT_MS", "")
  let assert Error(_) = outcome
  Nil
}

pub fn socket_that_stops_heartbeating_is_evicted_and_closed_test() -> Nil {
  let document_id = "heartbeat-evict"
  let topic = "document:" <> tenant <> ":" <> document_id
  let socket_id = "s-heartbeat"

  // Read at config time only, so restoring it immediately keeps every other
  // test on the 60 s default.
  setenv("FLOODGATE_HEARTBEAT_TIMEOUT_MS", timeout_ms)
  let assert Ok(#(channels, document_session)) =
    floodgate.start_with_backend(tenant, secret, {
      memory_store.new() |> should.be_ok
    })
  setenv("FLOODGATE_HEARTBEAT_TIMEOUT_MS", "")

  let closed = process.new_subject()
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
      codec: Some(server.server_codec()),
      seed: socket.empty_seed(),
      close: fn() { process.send(closed, Nil) },
    )

  // A Socket.IO join is the connect_document payload itself, so one frame puts
  // this client in the session roster.
  let token =
    auth.mint_token(
      tenant,
      document_id,
      ["doc:read"],
      "user-1",
      secret,
      now(),
      3600,
    )
  let assert Ok(Nil) =
    transport.route_decoded(
      channels,
      socket_id,
      connect_frame(topic, document_id, token),
    )
  // Routing is a cast, so wait for the connect response before observing the
  // roster it was built from.
  let assert Ok(_connected) = process.receive(sent, 1000)
  session.clients(document_session, topic) |> should.equal(Ok([socket_id]))

  // Now go silent. No heartbeat ever arrives. The closer firing means the
  // The runtime has already run the channel's terminate, which returns the
  // client to the session.
  let assert Ok(Nil) = process.receive(closed, 2000)
  session.clients(document_session, topic) |> should.equal(Ok([]))
}

fn connect_frame(
  topic: String,
  document_id: String,
  token: String,
) -> codec.Inbound {
  codec.inbound(
    None,
    None,
    topic,
    Join,
    dynamic.properties([
      #(dynamic.string("tenantId"), dynamic.string(tenant)),
      #(dynamic.string("id"), dynamic.string(document_id)),
      #(dynamic.string("token"), dynamic.string(token)),
      #(dynamic.string("mode"), dynamic.string("read")),
    ]),
  )
}

@external(erlang, "floodgate_ffi", "now_seconds")
fn now() -> Int

@external(erlang, "floodgate_ffi", "setenv")
fn setenv(name: String, value: String) -> Nil
