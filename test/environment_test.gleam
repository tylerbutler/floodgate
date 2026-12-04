import exception
import gleam/bit_array
import gleam/option.{None, Some}
import gleeunit/should
import runtime_test_support as runtime

// CI tests only. Every write is scoped to a unique key; no local BEAM run is
// needed to format or review these tests.
pub fn unicode_environment_roundtrip_test() {
  let name = runtime.unique_environment_name() <> "_環境_ключ"
  use <- runtime.with_environment(name, None)
  getenv(name, "absent") |> should.equal("absent")
  use <- runtime.with_environment(name, Some("初期値"))
  runtime.environment_equals(name, "初期値") |> should.be_true
  getenv(name, "fallback") |> should.equal("初期値")
  setenv(name, "東京 — Привет 🌊") |> should.equal(Nil)
  runtime.environment_equals(name, "東京 — Привет 🌊") |> should.be_true
  getenv(name, "fallback") |> should.equal("東京 — Привет 🌊")
}

pub fn empty_environment_uses_default_test() {
  let name = runtime.unique_environment_name()
  use <- runtime.with_environment(name, Some(""))
  runtime.environment_present(name) |> should.be_true
  getenv(name, "既定値") |> should.equal("既定値")
}

pub fn environment_scope_restores_absent_empty_and_unicode_test() {
  let name = runtime.unique_environment_name()
  use <- runtime.with_environment(name, None)
  runtime.with_environment(name, Some(""), fn() {
    runtime.with_environment(name, Some("元の値"), fn() {
      runtime.with_environment(name, Some("temporary"), fn() { Nil })
      getenv(name, "fallback") |> should.equal("元の値")
    })
    runtime.environment_present(name) |> should.be_true
    getenv(name, "empty") |> should.equal("empty")
  })
  runtime.environment_present(name) |> should.be_false
}

pub fn environment_scope_restores_after_callback_error_test() {
  let name = runtime.unique_environment_name()
  use <- runtime.with_environment(name, Some("元の値"))
  let assert Error(exception.Errored(_)) =
    exception.rescue(fn() {
      runtime.with_environment(name, Some("temporary"), fn() {
        panic as "Expected callback error for environment restoration test"
      })
    })
  getenv(name, "fallback") |> should.equal("元の値")
}

pub fn invalid_utf8_name_uses_default_test() {
  // Invalid leading byte, truncated sequence, and UTF-8 encoded surrogate.
  getenv_bytes(<<255>>, "invalid") |> should.equal("invalid")
  getenv_bytes(<<226, 130>>, "incomplete") |> should.equal("incomplete")
  getenv_bytes(<<237, 160, 128>>, "surrogate") |> should.equal("surrogate")
}

pub fn invalid_setter_input_does_not_change_environment_test() {
  let name = runtime.unique_environment_name()
  let name_bytes = bit_array.from_string(name)
  use <- runtime.with_environment(name, Some("unchanged"))
  runtime.try_setenv(name_bytes, <<255>>) |> should.equal(Error(Nil))
  getenv(name, "fallback") |> should.equal("unchanged")
  runtime.try_setenv(name_bytes, <<226, 130>>) |> should.equal(Error(Nil))
  getenv(name, "fallback") |> should.equal("unchanged")
  runtime.try_setenv(name_bytes, <<237, 160, 128>>)
  |> should.equal(Error(Nil))
  getenv(name, "fallback") |> should.equal("unchanged")
  // A decoder must not use a valid prefix and discard the invalid suffix.
  runtime.try_setenv(<<name_bytes:bits, 255>>, <<"changed":utf8>>)
  |> should.equal(Error(Nil))
  getenv(name, "fallback") |> should.equal("unchanged")
}

@external(erlang, "floodgate_ffi", "getenv")
fn getenv(name: String, default: String) -> String

// The getter must reject malformed names before passing them to os:getenv.
@external(erlang, "floodgate_ffi", "getenv")
fn getenv_bytes(name: BitArray, default: String) -> String

@external(erlang, "floodgate_ffi", "setenv")
fn setenv(name: String, value: String) -> Nil
