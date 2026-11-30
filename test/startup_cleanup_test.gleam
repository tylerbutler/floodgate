import beryl/pubsub
import exception
import floodgate
import floodgate/memory_store
import floodgate/store
import gleam/erlang/process
import gleam/list
import gleeunit/should
import glisten/socket/options
import glisten/tcp
import runtime_test_support as runtime

pub fn backend_failure_releases_previously_started_oauth_tree_test() -> Nil {
  with_server_environment(fn() {
    // Pubsub is node-shared, not owned by an individual server startup.
    pubsub.start(pubsub.default_config()) |> should.be_ok
    let backend = memory_store.new() |> should.be_ok
    let before = runtime.processes()
    let observed = process.new_subject()
    let unavailable =
      store.Backend(..backend, open: fn() {
        let oauth = runtime.named_processes("floodgate_oauth_state")
        process.send(observed, #(oauth, runtime.new_processes(before)))
        Error(Nil)
      })
    floodgate.serve_with_backend(0, unavailable) |> should.equal(Error(Nil))
    let #(oauth, started) = process.receive(observed, 1000) |> should.be_ok
    let new_oauth = list.filter(oauth, fn(pid) { !list.contains(before, pid) })
    list.length(new_oauth) |> should.equal(1)
    await_stopped(started)
  })
}

pub fn occupied_port_returns_error_and_releases_started_server_components_test() -> Nil {
  with_server_environment(fn() {
    pubsub.start(pubsub.default_config()) |> should.be_ok
    let listener =
      tcp.listen(0, [
        options.Reuseaddr(False),
        options.Ip(options.Address(options.IpV4(127, 0, 0, 1))),
      ])
      |> should.be_ok
    use <- exception.defer(fn() { tcp.close(listener) |> should.be_ok })
    let #(_, port) = tcp.sockname(listener) |> should.be_ok
    let backend = memory_store.new() |> should.be_ok
    let before = runtime.processes()
    let observed = process.new_subject()
    let observed_backend =
      store.Backend(..backend, open: fn() {
        process.send(observed, runtime.new_processes(before))
        backend.open()
      })
    floodgate.serve_with_backend(port, observed_backend)
    |> should.equal(Error(Nil))
    let started = process.receive(observed, 1000) |> should.be_ok
    { list.length(started) > 3 } |> should.be_true
    await_stopped(started)
    runtime.await(
      fn() {
        list.append(
          runtime.named_processes("glisten_listener"),
          runtime.named_processes("mist_factory_supervisor"),
        )
        |> list.all(fn(pid) { list.contains(before, pid) })
      },
      300,
    )
  })
}

fn await_stopped(pids: List(process.Pid)) -> Nil {
  runtime.await(
    fn() { list.all(pids, fn(pid) { !process.is_alive(pid) }) },
    300,
  )
}

fn with_server_environment(run: fn() -> Nil) -> Nil {
  let secret = getenv("FLOODGATE_JWT_SECRET", "")
  let bind = getenv("FLOODGATE_BIND", "")
  setenv("FLOODGATE_JWT_SECRET", "startup-cleanup-test-secret")
  setenv("FLOODGATE_BIND", "127.0.0.1")
  use <- exception.defer(fn() {
    setenv("FLOODGATE_JWT_SECRET", secret)
    setenv("FLOODGATE_BIND", bind)
  })
  run()
}

@external(erlang, "floodgate_ffi", "getenv")
fn getenv(name: String, default: String) -> String

@external(erlang, "floodgate_ffi", "setenv")
fn setenv(name: String, value: String) -> Nil
