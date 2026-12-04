//// Test-only helpers for isolated shared stores on the Erlang target.
//// Shelf has no typed DETS-only crash or ETS protection inspection API.
//// Shelf close also deletes ETS, so it cannot model a failed file alone.

import exception
import floodgate/shelf_store
import floodgate/store
import gleam/bit_array
import gleam/crypto
import gleam/erlang/process
import gleam/list
import gleeunit/should
import runtime_test_support as runtime

/// Run shared-table operations without a document supervisor. Do not start a
/// supervisor for this name or use document operations on this backend.
/// Cleanup stops the current owner, including an owner started by `restart`.
/// Files remain under build/ for inspection.
pub fn with_store(
  run: fn(store.Backend, process.Name(shelf_store.Message), String) -> Nil,
) -> Nil {
  let directory =
    "build/floodgate_shared_test/"
    <> { crypto.strong_random_bytes(16) |> bit_array.base16_encode }
  let name = shelf_store.new_name()
  let backend = shelf_store.from_name(name, directory)
  use <- exception.defer(fn() { stop(name, directory) })
  start(name, directory)
  run(backend, name, directory)
}

/// Start one standalone owner. The name and directory must belong to this
/// test alone. Startup failures are test failures.
pub fn start(
  name: process.Name(shelf_store.Message),
  directory: String,
) -> Nil {
  let started = shelf_store.start_named(name, directory) |> should.be_ok
  process.unlink(started.pid)
  Nil
}

/// Stop only the owner registered under this test's name. Wait for its monitor
/// and the observed DETS processes before the directory can be reused.
/// No other process may start this name or open this directory during cleanup.
pub fn stop(name: process.Name(shelf_store.Message), directory: String) -> Nil {
  // DETS removes registry entries before its file processes finish closing.
  // Capture these PIDs before killing the owner; never kill the file processes.
  let files = file_processes(directory)
  case process.subject_owner(process.named_subject(name)) {
    Ok(pid) -> kill_and_wait(pid)
    Error(Nil) -> Nil
  }
  list.each(files, await_exit)
  runtime.await(fn() { files_closed(directory) }, 500)
}

/// Reopen persisted shared tables under the same name without a supervisor.
pub fn restart(
  name: process.Name(shelf_store.Message),
  directory: String,
) -> Nil {
  stop(name, directory)
  start(name, directory)
}

/// Start two unlinked workers at a shared barrier. Each receive has a 5000 ms
/// limit. Cleanup kills only these workers, including when a receive fails.
pub fn concurrently(left: fn() -> a, right: fn() -> b) -> #(a, b) {
  let left_ready = process.new_subject()
  let right_ready = process.new_subject()
  let left_output = process.new_subject()
  let right_output = process.new_subject()
  let left_pid =
    process.spawn_unlinked(fn() {
      let release = process.new_subject()
      process.send(left_ready, release)
      process.receive(release, 5000) |> should.be_ok
      process.send(left_output, left())
    })
  use <- exception.defer(fn() { kill_and_wait(left_pid) })
  let right_pid =
    process.spawn_unlinked(fn() {
      let release = process.new_subject()
      process.send(right_ready, release)
      process.receive(release, 5000) |> should.be_ok
      process.send(right_output, right())
    })
  use <- exception.defer(fn() { kill_and_wait(right_pid) })
  let release_left = process.receive(left_ready, 5000) |> should.be_ok
  let release_right = process.receive(right_ready, 5000) |> should.be_ok
  process.send(release_left, Nil)
  process.send(release_right, Nil)
  let left_result = process.receive(left_output, 5000) |> should.be_ok
  let right_result = process.receive(right_output, 5000) |> should.be_ok
  #(left_result, right_result)
}

fn kill_and_wait(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  use <- exception.defer(fn() { process.demonitor_process(monitor) })
  process.unlink(pid)
  process.kill(pid)
  receive_down(monitor)
}

fn await_exit(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  use <- exception.defer(fn() { process.demonitor_process(monitor) })
  receive_down(monitor)
}

fn receive_down(monitor: process.Monitor) -> Nil {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive(5000)
  |> should.be_ok
}

/// Create this directory and its parents. Return the file error as text.
@external(erlang, "floodgate_shelf_ffi", "ensure_dir")
pub fn ensure_directory(path: String) -> Result(Nil, String)

/// Crash only the DETS file process for this test's exact, unique file path.
/// Leave the shared owner's ETS intact. The test must prevent concurrent
/// opens or restarts for this path. This is not a flush; reopen can need repair.
/// Wait up to 5000 ms for process death and DETS registry cleanup. Missing or
/// ambiguous paths, a missing file process, or timeout return Error(Nil).
/// Unexpected Erlang exceptions remain process failures.
@external(erlang, "shared_store_test_support_ffi", "crash_file")
pub fn crash_file(path: String) -> Result(Nil, Nil)

/// Observe whether DETS lists no open file in this directory or its children.
/// Paths must use the same spelling, without symlink or `..` aliases.
/// For restart, use `stop`, which also waits for file-process termination.
@external(erlang, "shared_store_test_support_ffi", "files_closed")
pub fn files_closed(directory: String) -> Bool

/// Check all five published shared tables. Missing tables return False.
/// Shelf handles stay inside the FFI; no mutation or handle access is exposed.
@external(erlang, "shared_store_test_support_ffi", "tables_protected")
pub fn tables_protected(name: process.Name(shelf_store.Message)) -> Bool

@external(erlang, "shared_store_test_support_ffi", "file_processes")
fn file_processes(directory: String) -> List(process.Pid)
