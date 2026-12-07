//// Bounded, single-use CSRF-state bookkeeping with an explicit clock.
//// An ordered expiry index avoids scanning valid attempts on insertion.

import gleam/dict.{type Dict}

/// One in-flight login attempt: the PKCE code verifier generated alongside
/// the CSRF state, and when that state stops being acceptable.
pub type Entry {
  Entry(code_verifier: String, expires_at: Int)
}

pub const maximum_states = 10_000

pub const expiry_batch_size = 64

pub type PutError {
  CapacityReached
  StateAlreadyPresent
}

pub opaque type StateTable {
  StateTable(entries: Dict(String, Entry), expiry: ExpiryIndex)
}

pub fn new() -> StateTable {
  StateTable(dict.new(), expiry_new())
}

/// Record a new in-flight login attempt, keyed by its CSRF state token.
/// Prune at most `expiry_batch_size` expired entries, then reject overflow
/// or a duplicate without replacing any valid attempt.
pub fn put(
  table: StateTable,
  state: String,
  code_verifier: String,
  now: Int,
  ttl_seconds: Int,
) -> #(StateTable, Result(Nil, PutError)) {
  let table = expire(table, now)
  case dict.has_key(table.entries, state) {
    True -> #(table, Error(StateAlreadyPresent))
    False ->
      case dict.size(table.entries) >= maximum_states {
        True -> #(table, Error(CapacityReached))
        False -> {
          let expires_at = now + ttl_seconds
          #(
            StateTable(
              dict.insert(
                table.entries,
                state,
                Entry(code_verifier:, expires_at:),
              ),
              expiry_insert(table.expiry, #(expires_at, state)),
            ),
            Ok(Nil),
          )
        }
      }
  }
}

/// Validate and consume a CSRF state token: always removes it — single-use,
/// whether or not it turns out to be expired or unknown — and succeeds only
/// when it was both present and not yet expired at `now`.
pub fn take(
  table: StateTable,
  state: String,
  now: Int,
) -> #(StateTable, Result(String, Nil)) {
  case dict.get(table.entries, state) {
    Error(Nil) -> #(table, Error(Nil))
    Ok(entry) -> {
      let table =
        StateTable(
          dict.delete(table.entries, state),
          expiry_delete(table.expiry, #(entry.expires_at, state)),
        )
      case now < entry.expires_at {
        True -> #(table, Ok(entry.code_verifier))
        False -> #(table, Error(Nil))
      }
    }
  }
}

/// Drop at most `expiry_batch_size` entries that have expired by `now`.
pub fn expire(table: StateTable, now: Int) -> StateTable {
  expire_batch(table, now, expiry_batch_size)
}

fn expire_batch(table: StateTable, now: Int, remaining: Int) -> StateTable {
  case remaining <= 0 {
    True -> table
    False ->
      case expiry_first(table.expiry) {
        Ok(#(expires_at, state)) if expires_at <= now ->
          expire_batch(
            StateTable(
              dict.delete(table.entries, state),
              expiry_delete(table.expiry, #(expires_at, state)),
            ),
            now,
            remaining - 1,
          )
        Ok(_) | Error(Nil) -> table
      }
  }
}

pub fn size(table: StateTable) -> Int {
  dict.size(table.entries)
}

pub type ExpiryIndex

@external(erlang, "floodgate_oauth_state_ffi", "expiry_new")
fn expiry_new() -> ExpiryIndex

@external(erlang, "floodgate_oauth_state_ffi", "expiry_insert")
fn expiry_insert(index: ExpiryIndex, key: #(Int, String)) -> ExpiryIndex

@external(erlang, "floodgate_oauth_state_ffi", "expiry_delete")
fn expiry_delete(index: ExpiryIndex, key: #(Int, String)) -> ExpiryIndex

@external(erlang, "floodgate_oauth_state_ffi", "expiry_first")
fn expiry_first(index: ExpiryIndex) -> Result(#(Int, String), Nil)
