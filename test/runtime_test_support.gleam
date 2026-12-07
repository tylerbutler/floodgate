//// Test-only BEAM observations. The pinned typed process and shelf APIs do
//// not expose monitor/mailbox or ETS/DETS ownership inspection. The narrow
//// test FFI normalizes absent observations into Results. Resource handles
//// stay opaque; only arbitrary mailbox payloads use Dynamic.

import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option}
import gleam/string
import gleeunit/should

/// Borrowed ETS identifier, which can still be inspected after table deletion.
pub type EtsTable

// An entry from process_info(Pid, monitors), not a process.Monitor reference.
// Only the foreign predicate interprets the entry's process/port/name shape.
type ObservedMonitor

pub fn monitor_count() -> Int {
  monitors(process.self()) |> should.be_ok |> list.length
}

pub fn message_count() -> Int {
  messages() |> list.length
}

/// Snapshot of a local process mailbox length. A vanished process is absent.
@external(erlang, "runtime_test_support_ffi", "message_count_for")
pub fn message_count_for(pid: process.Pid) -> Result(Int, Nil)

/// Snapshot of a local process's monitored concrete process PIDs.
/// Excludes named and port monitors. A vanished process returns Error(Nil).
/// Observation only: creates no monitors and does not guarantee target liveness.
@external(erlang, "runtime_test_support_ffi", "monitored_processes")
pub fn monitored_processes(pid: process.Pid) -> Result(List(process.Pid), Nil)

pub fn named_processes(prefix: String) -> List(process.Pid) {
  processes()
  |> list.filter(fn(pid) {
    case registered_name(pid) {
      Ok(name) -> string.starts_with(atom.to_string(name), prefix)
      Error(_) -> False
    }
  })
}

pub fn new_processes(before: List(process.Pid)) -> List(process.Pid) {
  processes() |> list.filter(fn(pid) { !list.contains(before, pid) })
}

pub fn owned_tables(owners: List(process.Pid)) -> List(EtsTable) {
  ets_tables()
  |> list.filter(fn(table) {
    case ets_owner(table) {
      Ok(owner) -> list.contains(owners, owner)
      Error(Nil) -> False
    }
  })
}

pub fn guardians(owners: List(process.Pid)) -> List(process.Pid) {
  processes()
  |> list.filter(fn(pid) {
    case monitors(pid) {
      Error(Nil) -> False
      Ok(monitors) ->
        list.any(owners, fn(owner) {
          list.any(monitors, fn(monitor) { monitors_process(monitor, owner) })
        })
    }
  })
}

pub fn await(condition: fn() -> Bool, attempts: Int) -> Nil {
  case condition(), attempts > 0 {
    True, _ -> Nil
    False, True -> {
      process.sleep(10)
      await(condition, attempts - 1)
    }
    False, False -> False |> should.be_true
  }
}

@external(erlang, "runtime_test_support_ffi", "monitors")
fn monitors(pid: process.Pid) -> Result(List(ObservedMonitor), Nil)

@external(erlang, "runtime_test_support_ffi", "monitors_process")
fn monitors_process(monitor: ObservedMonitor, pid: process.Pid) -> Bool

@external(erlang, "runtime_test_support_ffi", "messages")
fn messages() -> List(Dynamic)

@external(erlang, "runtime_test_support_ffi", "registered_name")
fn registered_name(pid: process.Pid) -> Result(atom.Atom, Nil)

@external(erlang, "erlang", "processes")
pub fn processes() -> List(process.Pid)

@external(erlang, "ets", "all")
fn ets_tables() -> List(EtsTable)

@external(erlang, "runtime_test_support_ffi", "ets_owner")
fn ets_owner(table: EtsTable) -> Result(process.Pid, Nil)

@external(erlang, "runtime_test_support_ffi", "table_alive")
pub fn table_alive(table: EtsTable) -> Bool

@external(erlang, "dets", "all")
pub fn dets_tables() -> List(atom.Atom)

@external(erlang, "runtime_test_support_ffi", "file_alive")
pub fn file_alive(table: atom.Atom) -> Bool

// Suspend only the isolated test caller, never the test runner or a service.
@external(erlang, "erlang", "suspend_process")
pub fn suspend(pid: process.Pid) -> Bool

@external(erlang, "erlang", "resume_process")
pub fn resume(pid: process.Pid) -> Bool

/// Run a synchronous callback with one environment key set or unset.
/// Restore the original decoded OS text, including absent versus empty, on
/// return or exception. OTP fallback cannot preserve malformed native bytes.
/// Do not access this key concurrently or kill the caller.
/// Use unique keys except when a configuration test requires a fixed name.
@external(erlang, "runtime_test_support_ffi", "with_environment")
pub fn with_environment(
  name: String,
  value: Option(String),
  run: fn() -> a,
) -> a

@external(erlang, "runtime_test_support_ffi", "environment_present")
pub fn environment_present(name: String) -> Bool

/// Compare decoded Unicode directly with the OS, not through the getter.
@external(erlang, "runtime_test_support_ffi", "environment_equals")
pub fn environment_equals(name: String, value: String) -> Bool

@external(erlang, "runtime_test_support_ffi", "unique_environment_name")
pub fn unique_environment_name() -> String

/// Test invalid UTF-8 without claiming that the byte sequences are Strings.
/// Only error:badarg becomes Error(Nil); other process failures propagate.
@external(erlang, "runtime_test_support_ffi", "try_setenv")
pub fn try_setenv(name: BitArray, value: BitArray) -> Result(Nil, Nil)

/// Unix-only inherited native-byte probe in isolated child VMs. No host
/// environment writes. Success is the getter's UTF-8 output; failures retain
/// child output as bytes, or return a fixed diagnostic. Other defects propagate.
@external(erlang, "runtime_test_support_ffi", "native_environment_value")
pub fn native_environment_value(value: BitArray) -> Result(BitArray, BitArray)
