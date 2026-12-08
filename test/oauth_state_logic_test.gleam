import floodgate/oauth_state_logic as logic
import gleam/int
import gleeunit/should

fn put(
  table: logic.StateTable,
  state: String,
  verifier: String,
  now: Int,
  ttl: Int,
) -> logic.StateTable {
  let #(table, stored) = logic.put(table, state, verifier, now, ttl)
  stored |> should.equal(Ok(Nil))
  table
}

// ─────────────────────────────────────────────────────────────────────────────
// Single-use — a validated state cannot be validated again.
// ─────────────────────────────────────────────────────────────────────────────

pub fn take_returns_the_code_verifier_on_first_use_test() -> Nil {
  let table = logic.new() |> put("state-1", "verifier-1", 1000, 180)
  let #(_table, result) = logic.take(table, "state-1", 1001)
  result |> should.equal(Ok("verifier-1"))
}

pub fn take_consumes_the_entry_so_a_second_take_fails_test() -> Nil {
  let table = logic.new() |> put("state-1", "verifier-1", 1000, 180)
  let #(table, first) = logic.take(table, "state-1", 1001)
  first |> should.equal(Ok("verifier-1"))

  let #(_table, second) = logic.take(table, "state-1", 1001)
  second |> should.equal(Error(Nil))
}

// ─────────────────────────────────────────────────────────────────────────────
// Expiry — deterministic via an injected `now`, never a sleep.
// ─────────────────────────────────────────────────────────────────────────────

pub fn take_succeeds_the_instant_before_expiry_test() -> Nil {
  let table = logic.new() |> put("state-1", "verifier-1", 1000, 180)
  // expires_at = 1180; 1179 is still valid.
  let #(_table, result) = logic.take(table, "state-1", 1179)
  result |> should.equal(Ok("verifier-1"))
}

pub fn take_fails_at_or_after_expiry_test() -> Nil {
  let table = logic.new() |> put("state-1", "verifier-1", 1000, 180)
  let #(_table, result) = logic.take(table, "state-1", 1180)
  result |> should.equal(Error(Nil))
}

/// Even an expired entry is consumed (removed) on the failed `take` — single-
/// use applies whether or not the token turned out to still be valid, so a
/// second attempt with a *corrected* clock cannot resurrect it.
pub fn expired_take_still_consumes_the_entry_test() -> Nil {
  let table = logic.new() |> put("state-1", "verifier-1", 1000, 180)
  let #(table, first) = logic.take(table, "state-1", 1180)
  first |> should.equal(Error(Nil))

  let #(_table, second) = logic.take(table, "state-1", 1001)
  second |> should.equal(Error(Nil))
}

// ─────────────────────────────────────────────────────────────────────────────
// Mismatch/unknown state — never seen before, or belongs to a different
// login attempt.
// ─────────────────────────────────────────────────────────────────────────────

pub fn take_unknown_state_fails_test() -> Nil {
  let table = logic.new()
  let #(_table, result) = logic.take(table, "never-stored", 1000)
  result |> should.equal(Error(Nil))
}

pub fn take_does_not_confuse_two_concurrent_attempts_test() -> Nil {
  let table =
    logic.new()
    |> put("state-a", "verifier-a", 1000, 180)
    |> put("state-b", "verifier-b", 1000, 180)

  let #(table, a) = logic.take(table, "state-a", 1001)
  a |> should.equal(Ok("verifier-a"))

  // state-a is consumed, but state-b is untouched.
  let #(_table, b) = logic.take(table, "state-b", 1001)
  b |> should.equal(Ok("verifier-b"))
}

// ─────────────────────────────────────────────────────────────────────────────
// Opportunistic sweep on `put` — see the module doc for why this replaces a
// scheduled cleanup timer.
// ─────────────────────────────────────────────────────────────────────────────

pub fn put_sweeps_already_expired_entries_test() -> Nil {
  let table = logic.new() |> put("stale", "stale-verifier", 1000, 1)
  // stale expires at 1001; a later put at now=2000 should drop it.
  let table = put(table, "fresh", "fresh-verifier", 2000, 180)

  let #(_table, stale_result) = logic.take(table, "stale", 2000)
  stale_result |> should.equal(Error(Nil))

  let #(_table, fresh_result) = logic.take(table, "fresh", 2000)
  fresh_result |> should.equal(Ok("fresh-verifier"))
}

pub fn expire_drops_only_entries_past_now_test() -> Nil {
  let table =
    logic.new()
    |> put("old", "old-verifier", 1000, 1)
    |> put("new", "new-verifier", 1000, 500)

  let table = logic.expire(table, 1002)

  let #(table, old_result) = logic.take(table, "old", 1002)
  old_result |> should.equal(Error(Nil))

  let #(_table, new_result) = logic.take(table, "new", 1002)
  new_result |> should.equal(Ok("new-verifier"))
}

fn filled_table(ttl: Int) -> logic.StateTable {
  int.range(1, 10_001, logic.new(), fn(table, number) {
    put(table, int.to_string(number), "verifier", 1000, ttl)
  })
}

pub fn exact_capacity_rejects_next_attempt_without_eviction_test() -> Nil {
  let table = filled_table(180)
  logic.size(table) |> should.equal(10_000)
  let #(table, rejected) = logic.put(table, "overflow", "new", 1001, 180)
  rejected |> should.equal(Error(logic.CapacityReached))
  logic.size(table) |> should.equal(10_000)
  int.range(1, 10_001, table, fn(table, number) {
    let #(table, taken) = logic.take(table, int.to_string(number), 1001)
    taken |> should.equal(Ok("verifier"))
    table
  })
  |> logic.size
  |> should.equal(0)
}

pub fn expiry_frees_capacity_in_bounded_batches_test() -> Nil {
  let table = filled_table(1)
  let #(table, stored) = logic.put(table, "fresh", "fresh", 1001, 180)
  stored |> should.equal(Ok(Nil))
  logic.size(table) |> should.equal(10_000 - logic.expiry_batch_size + 1)
  let table = logic.expire(table, 1001)
  logic.size(table) |> should.equal(10_000 - 2 * logic.expiry_batch_size + 1)
  let #(_, fresh) = logic.take(table, "fresh", 1001)
  fresh |> should.equal(Ok("fresh"))
}

pub fn duplicate_preserves_verifier_and_consume_frees_capacity_test() -> Nil {
  let table = filled_table(180)
  let #(table, duplicate) = logic.put(table, "1", "replacement", 1001, 500)
  duplicate |> should.equal(Error(logic.StateAlreadyPresent))
  let #(table, taken) = logic.take(table, "1", 1001)
  taken |> should.equal(Ok("verifier"))
  let #(table, stored) = logic.put(table, "fresh", "fresh", 1001, 180)
  stored |> should.equal(Ok(Nil))
  logic.size(table) |> should.equal(10_000)
  let #(_, reused) = logic.take(table, "1", 1001)
  reused |> should.equal(Error(Nil))
}

pub fn expiry_orders_mixed_ttls_and_consumption_leaves_no_tombstones_test() -> Nil {
  let table =
    int.range(1, 1001, logic.new(), fn(table, number) {
      let state = int.to_string(number)
      let table = put(table, state, "consumed", 1000, 1)
      let #(table, taken) = logic.take(table, state, 1000)
      taken |> should.equal(Ok("consumed"))
      table
    })
    |> put("long-lived", "long-lived", 1000, 500)
    |> put("short-lived", "short-lived", 1000, 1)
    |> logic.expire(1001)
  logic.size(table) |> should.equal(1)
  let #(_, kept) = logic.take(table, "long-lived", 1001)
  kept |> should.equal(Ok("long-lived"))
}
