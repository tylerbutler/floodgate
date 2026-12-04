import beryl
import beryl/snapshot
import beryl/socket
import beryl/transport
import beryl/transport/server
import beryl/wire
import beryl/wire/codec
import exception
import floodgate/socketio_transport as socketio
import gleam/bit_array
import gleam/erlang/atom
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor
import gleam/string
import gleeunit/should
import glisten/socket as glisten_socket
import glisten/tcp
import glisten/transport as glisten_transport
import mist
import mist/internal/websocket
import runtime_test_support

type Runtime {
  Runtime(
    sockets: beryl.Sockets,
    state: server.ConnectionState,
    selector: process.Selector(server.SendRequest),
  )
}

fn with_runtime(frame: codec.Frame, run: fn(Runtime) -> Nil) -> Nil {
  let codec =
    codec.new(
      decode_text: wire.decode_message,
      encode_reply: fn(_, _, _, _, _) { Ok(frame) },
      encode_push: fn(_, _, _) { Ok(frame) },
      encode_heartbeat_reply: fn(_) { Ok(frame) },
    )
  let config =
    beryl.config(codec)
    |> beryl.with_max_connections(1)
    |> beryl.with_max_inbound_frame_bytes(1024)
  let assert Ok(#(sockets, spec)) =
    beryl.child_spec(
      config,
      init: fn(_info: socket.ConnectInfo(Nil)) { #(Nil, []) },
      update: fn(model, input) {
        case input {
          socket.Join(_, _, ref) ->
            socket.Next(model, [socket.AcceptJoin(ref, None)])
          socket.Message(_, _, _, Some(ref)) ->
            socket.Next(model, [socket.ReplyOk(ref, json.null())])
          _ -> socket.Next(model, [])
        }
      },
    )
  let assert Ok(_) =
    static_supervisor.new(static_supervisor.OneForOne)
    |> static_supervisor.add(spec)
    |> static_supervisor.start()
  use <- exception.defer(fn() { beryl.stop(sockets) |> should.be_ok })
  let permit =
    transport.acquire_connection_slot(sockets, "127.0.0.1")
    |> should.be_ok
  let config =
    server.default_config("/socket.io")
    |> server.with_outbound_limits(max_frames: 1, max_bytes: case frame {
      codec.TextFrame(text) -> string.byte_size(text)
      codec.BinaryFrame(data) -> bit_array.byte_size(data)
    })
    |> should.be_ok
  let #(state, selector) =
    server.init_connection(
      sockets: sockets,
      seed: socket.empty_seed(),
      connection_permit: permit,
      base_selector: process.new_selector(),
      config: config,
      force_close: fn() { Ok(Nil) },
      logger_name: "floodgate.socketio.test",
      telemetry: transport.telemetry(sockets, transport.Mist),
      codec: None,
    )
  use <- exception.defer(fn() { server.close_connection(state) })
  run(Runtime(sockets, state, selector))
}

fn connection(socket: glisten_socket.Socket) -> mist.WebsocketConnection {
  websocket.WebsocketConnection(socket, glisten_transport.Tcp, None)
}

fn start(
  runtime: Runtime,
  connection: mist.WebsocketConnection,
) -> #(socketio.ConnectionState, process.Selector(socketio.Message)) {
  let assert #(state, Some(selector)) =
    socketio.initialize(
      runtime.state,
      "transport-test",
      runtime.selector,
      connection,
      1024,
    )
  #(state, selector)
}

fn read_text(peer: glisten_socket.Socket) -> String {
  let assert Ok(<<129, length>>) = tcp.receive_timeout(peer, 2, 1000)
  tcp.receive_timeout(peer, length, 1000)
  |> should.be_ok
  |> bit_array.to_string
  |> should.be_ok
}

pub fn only_top_level_ping_events_receive_correlated_acks_test() -> Nil {
  use server_socket, peer <- with_socket_pair
  use runtime <- with_runtime(codec.TextFrame("2"))
  let connection = connection(server_socket)
  let #(state, _) = start(runtime, connection)
  let _ = read_text(peer)
  list.each(
    [
      "4217[\"submitOp\",[[\"ping\",{\"value\":1}]]]",
      "4218[\"submitOp\",{\"nested\":[\"ping\"]}]",
      "4219[\"pingish\"]",
      "42[\"ping\"]",
      "42-1[\"ping\"]",
      "42+1[\"ping\"]",
      "4220[\"ping\"",
    ],
    fn(frame) {
      socketio.on_message(state, mist.Text(frame), connection)
      |> should.not_equal(mist.stop())
      tcp.receive_timeout(peer, 0, 20)
      |> should.equal(Error(glisten_socket.Timeout))
    },
  )
  list.each(["0", "001", "123456789012345678901234567890"], fn(id) {
    socketio.on_message(
      state,
      mist.Text("42" <> id <> "[\"ping\",{\"nested\":[\"ping\"]}]"),
      connection,
    )
    |> should.not_equal(mist.stop())
    read_text(peer) |> should.equal("43" <> id <> "[]")
  })
}

pub fn real_outbound_ping_releases_budget_without_another_timer_test_() -> #(
  atom.Atom,
  Int,
  fn() -> Nil,
) {
  #(atom.create("timeout"), 15, outbound_ping_budget_and_timer)
}

pub fn oversized_events_stop_before_control_acknowledgment_test() -> Nil {
  list.each(["7", "bad"], fn(id) {
    use server_socket, peer <- with_socket_pair
    use runtime <- with_runtime(codec.TextFrame("2"))
    let connection = connection(server_socket)
    let #(state, _) = start(runtime, connection)
    let _ = read_text(peer)
    let frame =
      "42" <> id <> "[\"ping\",\"" <> string.repeat("a", 1024) <> "\"]"
    socketio.on_message(state, mist.Text(frame), connection)
    |> should.equal(mist.stop())
    tcp.receive_timeout(peer, 0, 20)
    |> should.equal(Error(glisten_socket.Timeout))
  })
}

fn outbound_ping_budget_and_timer() -> Nil {
  use server_socket, peer <- with_socket_pair
  use runtime <- with_runtime(codec.TextFrame("2"))
  let connection = connection(server_socket)
  let #(state, selector) = start(runtime, connection)
  let _ = read_text(peer)
  // Each reply reserves the entire one-frame, one-byte budget.
  list.each(
    [
      "[\"join\",\"1\",\"room:test\",\"phx_join\",{}]",
      "[\"join\",\"2\",\"room:test\",\"echo\",{}]",
      "[\"join\",\"3\",\"room:test\",\"echo\",{}]",
    ],
    fn(frame) {
      socketio.on_message(state, mist.Text(frame), connection)
      |> should.not_equal(mist.stop())
      let assert Ok(socketio.Beryl(server.SendText("2", bytes)) as message) =
        process.selector_receive(selector, 1000)
      bytes |> should.equal(1)
      socketio.on_message(state, mist.Custom(message), connection)
      |> should.not_equal(mist.stop())
      read_text(peer) |> should.equal("2")
    },
  )
  process.selector_receive(selector, 11_000)
  |> should.equal(Ok(socketio.PingTick))
  process.selector_receive(selector, 100) |> should.equal(Error(Nil))
}

fn assert_released(runtime: Runtime) -> Nil {
  runtime_test_support.await(
    fn() {
      snapshot.get(runtime.sockets)
      |> should.be_ok
      |> snapshot.connected_sockets
      == 0
    },
    100,
  )
  let permit =
    transport.acquire_connection_slot(runtime.sockets, "127.0.0.1")
    |> should.be_ok
  transport.release_connection_slot(permit)
}

pub fn failed_handshake_stops_and_releases_admission_test() -> Nil {
  use server_socket, _peer <- with_socket_pair
  use runtime <- with_runtime(codec.TextFrame("2"))
  tcp.close(server_socket) |> should.be_ok
  let connection = connection(server_socket)
  let #(state, selector) = start(runtime, connection)
  let message = process.selector_receive(selector, 1000) |> should.be_ok
  message |> should.equal(socketio.Beryl(server.Close))
  socketio.on_message(state, mist.Custom(message), connection)
  |> should.equal(mist.stop())
  socketio.on_close(state)
  assert_released(runtime)
  process.selector_receive(selector, 0) |> should.equal(Error(Nil))
}

pub fn all_failed_writes_stop_and_release_admission_test() -> Nil {
  list.each(
    [
      mist.Text("40"),
      mist.Text("427[\"ping\"]"),
      mist.Custom(socketio.PingTick),
    ],
    fn(message) {
      use server_socket, peer <- with_socket_pair
      use runtime <- with_runtime(codec.TextFrame("2"))
      let connection = connection(server_socket)
      let #(state, _) = start(runtime, connection)
      let _ = read_text(peer)
      tcp.close(server_socket) |> should.be_ok
      socketio.on_message(state, message, connection)
      |> should.equal(mist.stop())
      socketio.on_close(state)
      assert_released(runtime)
    },
  )
}

pub fn failed_budgeted_writes_stop_and_release_admission_test() -> Nil {
  list.each(
    [
      codec.TextFrame("2"),
      codec.TextFrame("outbound"),
      codec.BinaryFrame(<<1, 2>>),
    ],
    fn(frame) {
      use server_socket, peer <- with_socket_pair
      use runtime <- with_runtime(frame)
      let connection = connection(server_socket)
      let #(state, selector) = start(runtime, connection)
      let _ = read_text(peer)
      socketio.on_message(
        state,
        mist.Text("[\"join\",\"1\",\"room:test\",\"phx_join\",{}]"),
        connection,
      )
      |> should.not_equal(mist.stop())
      let message = process.selector_receive(selector, 1000) |> should.be_ok
      tcp.close(server_socket) |> should.be_ok
      socketio.on_message(state, mist.Custom(message), connection)
      |> should.equal(mist.stop())
      socketio.on_close(state)
      assert_released(runtime)
    },
  )
}

@external(erlang, "socketio_transport_test_ffi", "with_socket_pair")
fn with_socket_pair(
  run: fn(glisten_socket.Socket, glisten_socket.Socket) -> Nil,
) -> Nil
