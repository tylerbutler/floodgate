//// Mist transport for the Engine.IO/Socket.IO framing expected by the
//// official Routerlicious driver.
////
//// Beryl's shared transport server owns admission, limits, runtime
//// registration, frame decoding, and runtime-triggered closes. This module
//// adds the Engine.IO opening packet, namespace connect acknowledgment, and
//// server ping timer required by Socket.IO.
//// Timer ticks are separate from budgeted Beryl writes. Failed writes stop
//// the connection so Mist releases its Beryl registration and admission slot.

import beryl.{type Sockets}
import beryl/transport
import beryl/transport/server
import dewdrop/server as fluid_codec
import floodgate/origin
import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/erlang/process.{type Subject}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import glisten/socket as glisten_socket
import glisten/transport as glisten_transport
import mist.{type Connection, type ResponseData, type WebsocketConnection}
import spillway/socketio

const ping_interval_ms = 10_000

const ping_timeout_ms = 20_000

@internal
pub type Message {
  Beryl(server.SendRequest)
  PingTick
}

@internal
pub opaque type ConnectionState {
  ConnectionState(
    runtime: server.ConnectionState,
    socket_id: String,
    ping_subject: Subject(Message),
    last_inbound_ms: Int,
  )
}

/// Build a combined `/socket.io/` WebSocket and HTTP request handler.
pub fn handler(
  sockets: Sockets,
  origin_policy: origin.OriginPolicy,
  http_fallback: fn(Request(Connection)) -> Response(ResponseData),
) -> fn(Request(Connection)) -> Response(ResponseData) {
  let config = transport_config(origin_policy)
  server.handler(
    upgrade: fn(request, next) { upgrade(request, sockets, config, next) },
    http_fallback: http_fallback,
  )
}

fn transport_config(
  policy: origin.OriginPolicy,
) -> server.TransportConfig(Connection) {
  let config = server.default_config("/socket.io")
  case policy {
    origin.SameOrigin -> config
    origin.AllowAll -> server.with_allow_all_origins(config)
    origin.AllowList(origins) -> server.with_allowed_origins(config, origins)
  }
}

fn upgrade(
  request: Request(Connection),
  sockets: Sockets,
  config: server.TransportConfig(Connection),
  next: fn() -> Response(ResponseData),
) -> Response(ResponseData) {
  let telemetry = transport.telemetry(sockets, transport.Mist)
  server.upgrade(
    request: request,
    sockets: sockets,
    config: config,
    telemetry: telemetry,
    request_ip: request_ip,
    reject: empty_response,
    accept: fn(metadata, permit) {
      mist.websocket(
        request: request,
        handler: on_message,
        on_init: fn(connection) {
          on_init(
            connection,
            request,
            metadata,
            sockets,
            permit,
            config,
            telemetry,
          )
        },
        on_close: on_close,
      )
    },
    next: next,
  )
}

fn empty_response(status: Int) -> Response(ResponseData) {
  response.new(status)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

fn request_ip(request: Request(Connection)) -> Result(String, Nil) {
  mist.get_connection_info(request.body)
  |> result.map(fn(info) { mist.ip_address_to_string(info.ip_address) })
}

fn on_init(
  connection: WebsocketConnection,
  request: Request(Connection),
  metadata: List(#(String, String)),
  sockets: Sockets,
  permit: transport.ConnectionPermit,
  config: server.TransportConfig(Connection),
  telemetry: transport.Telemetry,
) -> #(ConnectionState, Option(process.Selector(Message))) {
  let socket_id = generate_socket_id()
  let #(runtime, selector) =
    server.init_connection(
      sockets: sockets,
      seed: server.connect_seed(request, metadata),
      connection_permit: permit,
      base_selector: process.new_selector(),
      config: config,
      force_close: fn() { force_close(connection) },
      logger_name: "floodgate.socketio",
      telemetry: telemetry,
      codec: Some(fluid_codec.server_codec()),
    )
  initialize(
    runtime,
    socket_id,
    selector,
    connection,
    transport.max_inbound_frame_bytes(sockets),
  )
}

/// Complete transport setup after Beryl admission.
@internal
pub fn initialize(
  runtime: server.ConnectionState,
  socket_id: String,
  selector: process.Selector(server.SendRequest),
  connection: WebsocketConnection,
  max_payload: Int,
) -> #(ConnectionState, Option(process.Selector(Message))) {
  let ping_subject = process.new_subject()
  let selector =
    selector
    |> process.map_selector(Beryl)
    |> process.select(ping_subject)
  case
    mist.send_text_frame(
      connection,
      socketio.encode_open(
        socket_id,
        ping_interval_ms,
        ping_timeout_ms,
        max_payload,
      ),
    )
  {
    Ok(Nil) -> schedule_ping(ping_subject)
    // Mist's initializer cannot return Stop; deliver it through its selector.
    Error(_) -> process.send(ping_subject, Beryl(server.Close))
  }
  #(
    ConnectionState(
      runtime: runtime,
      socket_id: socket_id,
      ping_subject: ping_subject,
      last_inbound_ms: now_ms(),
    ),
    Some(selector),
  )
}

@internal
pub fn on_message(
  state: ConnectionState,
  message: mist.WebsocketMessage(Message),
  connection: WebsocketConnection,
) -> mist.Next(ConnectionState, Message) {
  case message {
    mist.Text(text) -> {
      let state = ConnectionState(..state, last_inbound_ms: now_ms())
      case server.handle_text_frame(state.runtime, text) {
        server.Stop -> mist.stop()
        server.Continue(runtime) -> {
          let state = ConnectionState(..state, runtime: runtime)
          case socket_ping_ack_id(text) {
            Some(id) -> send_text(connection, state, "43" <> id <> "[]")
            None ->
              case text == socketio.socket_connect_prefix {
                True ->
                  send_text(
                    connection,
                    state,
                    socketio.encode_connect_ack(state.socket_id),
                  )
                False -> mist.continue(state)
              }
          }
        }
      }
    }
    mist.Binary(data) ->
      resume(
        ConnectionState(..state, last_inbound_ms: now_ms()),
        server.handle_binary_frame(state.runtime, data),
      )
    mist.Closed | mist.Shutdown -> mist.stop()
    mist.Custom(Beryl(server.Close)) -> mist.stop()
    mist.Custom(Beryl(server.SendBinary(data, bytes))) ->
      resume(
        state,
        server.finish_outbound_write(
          state.runtime,
          bytes,
          mist.send_binary_frame(connection, data)
            |> result.map_error(fn(reason) {
              server.WriteFailed(glisten_socket.reason_to_string(reason))
            }),
        ),
      )
    mist.Custom(Beryl(server.SendText(text, bytes))) ->
      resume(
        state,
        server.finish_outbound_write(
          state.runtime,
          bytes,
          mist.send_text_frame(connection, text)
            |> result.map_error(fn(reason) {
              server.WriteFailed(glisten_socket.reason_to_string(reason))
            }),
        ),
      )
    mist.Custom(PingTick) ->
      case pong_overdue(state) {
        True -> mist.stop()
        False ->
          case mist.send_text_frame(connection, socketio.engine_ping()) {
            Ok(Nil) -> {
              schedule_ping(state.ping_subject)
              mist.continue(state)
            }
            Error(_) -> mist.stop()
          }
      }
  }
}

fn force_close(
  connection: WebsocketConnection,
) -> Result(Nil, server.ForceCloseError) {
  case glisten_transport.close(connection.transport, connection.socket) {
    Ok(Nil) | Error(glisten_socket.Closed) | Error(glisten_socket.Enotconn) ->
      Ok(Nil)
    Error(reason) ->
      Error(server.ForceCloseFailed(glisten_socket.reason_to_string(reason)))
  }
}

fn socket_ping_ack_id(text: String) -> Option(String) {
  case text {
    "42" <> rest ->
      case string.split_once(rest, "[") {
        Ok(#(id, payload)) if id != "" ->
          case
            list.all(string.to_graphemes(id), fn(digit) {
              list.contains(
                ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"],
                digit,
              )
            })
          {
            False -> None
            True ->
              case socketio.classify("42[" <> payload) {
                socketio.FluidEvent("ping", _) -> Some(id)
                _ -> None
              }
          }
        _ -> None
      }
    _ -> None
  }
}

fn resume(
  state: ConnectionState,
  outcome: server.FrameDisposition,
) -> mist.Next(ConnectionState, Message) {
  case outcome {
    server.Continue(runtime) ->
      mist.continue(ConnectionState(..state, runtime: runtime))
    server.Stop -> mist.stop()
  }
}

fn send_text(
  connection: WebsocketConnection,
  state: ConnectionState,
  text: String,
) -> mist.Next(ConnectionState, Message) {
  case mist.send_text_frame(connection, text) {
    Ok(Nil) -> mist.continue(state)
    Error(_) -> mist.stop()
  }
}

@internal
pub fn on_close(state: ConnectionState) -> Nil {
  server.close_connection(state.runtime)
}

fn schedule_ping(subject: Subject(Message)) -> Nil {
  let _ = process.send_after(subject, ping_interval_ms, PingTick)
  Nil
}

fn pong_overdue(state: ConnectionState) -> Bool {
  now_ms() - state.last_inbound_ms > ping_interval_ms + ping_timeout_ms
}

fn generate_socket_id() -> String {
  crypto.strong_random_bytes(16)
  |> bit_array.base16_encode()
}

@external(erlang, "floodgate_ffi", "now_ms")
fn now_ms() -> Int
