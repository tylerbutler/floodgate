import floodgate
import floodgate/admin_auth
import floodgate/memory_store
import floodgate/shelf_store
import floodgate/store
import gleam/bit_array
import gleam/crypto
import gleam/list
import gleeunit/should
import shared_store_test_support as shared

pub fn concurrent_admin_updates_agree_with_reopened_storage_test() -> Nil {
  use backend, name, directory <- shared.with_store
  let first = admin_auth.new_admin_user("shared", "first", "First", "", 1)
  let second = admin_auth.new_admin_user("shared", "second", "Second", "", 2)
  let session = admin_auth.new_admin_session("shared", 1, 60)
  let changed_session = admin_auth.AdminSession(..session, expires_at: 120)
  list.repeat(Nil, 20)
  |> list.each(fn(_) {
    let #(left, right) =
      shared.concurrently(fn() { store.put_admin_user(backend, first) }, fn() {
        store.put_admin_user(backend, second)
      })
    left |> should.equal(Ok(Nil))
    right |> should.equal(Ok(Nil))
    let #(left, right) =
      shared.concurrently(
        fn() { store.put_admin_session(backend, session) },
        fn() { store.put_admin_session(backend, changed_session) },
      )
    left |> should.equal(Ok(Nil))
    right |> should.equal(Ok(Nil))
    let user = store.get_admin_user(backend, first.id) |> should.be_ok
    [first, second] |> list.contains(user) |> should.be_true
    let saved_session =
      store.get_admin_session(backend, session.id) |> should.be_ok
    [session, changed_session]
    |> list.contains(saved_session)
    |> should.be_true
    shared.restart(name, directory)
    store.get_admin_user(backend, first.id) |> should.equal(Ok(user))
    store.get_admin_session(backend, session.id)
    |> should.equal(Ok(saved_session))
  })
  store.delete_admin_session(backend, session.id) |> should.equal(Ok(Nil))
  shared.restart(name, directory)
  store.get_admin_session(backend, session.id)
  |> should.equal(Error(store.NotFound))
}

/// A fresh, unique on-disk data directory so each run starts from empty DETS —
/// see `tenant_store_test.unique_dir` for why.
fn unique_directory() -> String {
  "build/floodgate_admin_store_test/"
  <> { crypto.strong_random_bytes(8) |> bit_array.base16_encode }
}

pub fn shelf_backend_satisfies_admin_user_and_session_boundary_test() -> Nil {
  assert_admin_backend_contract({
    shelf_store.new(unique_directory()) |> should.be_ok
  })
}

pub fn memory_backend_satisfies_admin_user_and_session_boundary_test() -> Nil {
  assert_admin_backend_contract({ memory_store.new() |> should.be_ok })
}

pub fn memory_sessions_prune_expired_rows_without_removing_valid_rows_test() -> Nil {
  assert_session_pruning(memory_store.new() |> should.be_ok)
}

pub fn shelf_session_pruning_persists_across_owner_restart_test() -> Nil {
  use backend, name, directory <- shared.with_store
  assert_session_pruning(backend)
  shared.restart(name, directory)
  store.get_admin_session(backend, "expired")
  |> should.equal(Error(store.NotFound))
  store.get_admin_session(backend, "valid")
  |> should.equal(Ok(admin_auth.AdminSession("valid", "user", 1000, 2000)))
  store.get_admin_session(backend, "boundary")
  |> should.equal(Ok(admin_auth.AdminSession("boundary", "user", 1000, 1061)))
}

fn assert_session_pruning(backend: store.Backend) -> Nil {
  list.each(
    [
      admin_auth.AdminSession("expired", "user", 1000, 1060),
      admin_auth.AdminSession("valid", "user", 1000, 2000),
      admin_auth.AdminSession("boundary", "user", 1000, 1061),
    ],
    fn(session) {
      store.put_admin_session(backend, session) |> should.equal(Ok(Nil))
    },
  )
  store.get_admin_session(backend, "expired") |> should.be_ok
  let fresh = admin_auth.AdminSession("fresh", "user", 1060, 2000)
  store.put_admin_session(backend, fresh) |> should.equal(Ok(Nil))
  store.get_admin_session(backend, "expired")
  |> should.equal(Error(store.NotFound))
  store.get_admin_session(backend, "valid")
  |> should.equal(Ok(admin_auth.AdminSession("valid", "user", 1000, 2000)))
  store.get_admin_session(backend, "boundary")
  |> should.equal(Ok(admin_auth.AdminSession("boundary", "user", 1000, 1061)))
  store.get_admin_session(backend, "fresh") |> should.equal(Ok(fresh))
}

pub fn shelf_pruning_failure_is_not_acknowledged_as_a_new_session_test() -> Nil {
  use backend, _name, directory <- shared.with_store
  let old = admin_auth.AdminSession("expired", "user", 1000, 1060)
  store.put_admin_session(backend, old) |> should.equal(Ok(Nil))
  shared.crash_file(directory <> "/admin_sessions.dets")
  |> should.equal(Ok(Nil))
  store.put_admin_session(
    backend,
    admin_auth.AdminSession("fresh", "user", 1060, 2000),
  )
  |> should.equal(Error(Nil))
  store.get_admin_session(backend, "fresh")
  |> should.equal(Error(store.NotFound))
}

/// The same contract, run against both backends, matching
/// `tenant_store_test.assert_tenant_backend_contract`'s pattern.
fn assert_admin_backend_contract(backend: store.Backend) -> Nil {
  // Unknown users/sessions report absence consistently.
  store.get_admin_user(backend, "no-such-github-id")
  |> should.equal(Error(store.NotFound))
  store.get_admin_session(backend, "no-such-session")
  |> should.equal(Error(store.NotFound))
  { store.admin_user_count(backend) |> should.be_ok } |> should.equal(0)

  // Put + get round-trips every field, keyed by the GitHub id (`user.id`).
  let user =
    admin_auth.new_admin_user(
      "1001",
      "octocat",
      "The Octocat",
      "oc@example.com",
      100,
    )
  { store.put_admin_user(backend, user) |> should.be_ok }
  store.get_admin_user(backend, "1001") |> should.equal(Ok(user))
  { store.admin_user_count(backend) |> should.be_ok } |> should.equal(1)

  // A second, distinct user is independent and is reflected in the count.
  let other = admin_auth.new_admin_user("2002", "other", "Other User", "", 200)
  { store.put_admin_user(backend, other) |> should.be_ok }
  { store.admin_user_count(backend) |> should.be_ok } |> should.equal(2)
  store.get_admin_user(backend, "1001") |> should.equal(Ok(user))
  store.get_admin_user(backend, "2002") |> should.equal(Ok(other))

  // put_admin_user overwrites by id rather than duplicating.
  let updated_user =
    admin_auth.new_admin_user(
      "1001",
      "octocat",
      "Updated Name",
      "oc@example.com",
      100,
    )
  { store.put_admin_user(backend, updated_user) |> should.be_ok }
  store.get_admin_user(backend, "1001") |> should.equal(Ok(updated_user))
  { store.admin_user_count(backend) |> should.be_ok } |> should.equal(2)

  // Sessions: put + get round-trips, delete forgets it.
  let session = admin_auth.new_admin_session("1001", 1000, 604_800)
  { store.put_admin_session(backend, session) |> should.be_ok }
  store.get_admin_session(backend, session.id) |> should.equal(Ok(session))

  { store.delete_admin_session(backend, session.id) |> should.be_ok }
  store.get_admin_session(backend, session.id)
  |> should.equal(Error(store.NotFound))

  // Deleting an already-absent session is a no-op, not an error.
  { store.delete_admin_session(backend, "never-existed") |> should.be_ok }
}

/// The shelf backend keeps admin users and sessions across a restart,
/// simulated by re-opening the same data directory — matching
/// `tenant_store_test.shelf_backend_persists_tenant_lifecycle_across_restart_test`.
pub fn shelf_backend_persists_admin_users_and_sessions_across_restart_test() -> Nil {
  let directory = unique_directory()
  let backend = {
    shelf_store.new(directory) |> should.be_ok
  }
  let user =
    admin_auth.new_admin_user(
      "3003",
      "persisted",
      "Persisted Admin",
      "p@example.com",
      100,
    )
  { store.put_admin_user(backend, user) |> should.be_ok }
  let session = admin_auth.new_admin_session("3003", 1000, 604_800)
  { store.put_admin_session(backend, session) |> should.be_ok }

  let reopened = {
    shelf_store.new(directory) |> should.be_ok
  }
  store.get_admin_user(reopened, "3003") |> should.equal(Ok(user))
  store.get_admin_session(reopened, session.id) |> should.equal(Ok(session))
  { store.admin_user_count(reopened) |> should.be_ok } |> should.equal(1)
}

pub fn cookie_session_authorizes_admin_api_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let user =
    admin_auth.new_admin_user(
      "cookie-user",
      "octocat",
      "Octocat",
      "octocat@example.com",
      1000,
    )
  let session = admin_auth.new_admin_session(user.id, 1000, 60)
  { store.put_admin_user(backend, user) |> should.be_ok }
  { store.put_admin_session(backend, session) |> should.be_ok }

  floodgate.admin_credentials_authorized(
    Error(Nil),
    Ok(session.id),
    "",
    backend,
    1059,
  )
  |> should.be_ok
  |> should.be_true
}

pub fn expired_cookie_session_does_not_authorize_admin_api_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let user =
    admin_auth.new_admin_user(
      "expired-user",
      "octocat",
      "Octocat",
      "octocat@example.com",
      1000,
    )
  let session = admin_auth.new_admin_session(user.id, 1000, 60)
  { store.put_admin_user(backend, user) |> should.be_ok }
  { store.put_admin_session(backend, session) |> should.be_ok }

  floodgate.admin_credentials_authorized(
    Error(Nil),
    Ok(session.id),
    "",
    backend,
    1060,
  )
  |> should.be_ok
  |> should.be_false
}

pub fn unavailable_session_storage_is_not_invalid_credentials_test() -> Nil {
  let backend = memory_store.from_name(memory_store.new_name())
  let user = admin_auth.new_admin_user("unavailable", "user", "User", "", 0)
  let session = admin_auth.new_admin_session(user.id, 0, 60)
  store.put_admin_user(backend, user) |> should.equal(Error(Nil))
  store.put_admin_session(backend, session) |> should.equal(Error(Nil))
  floodgate.admin_credentials_authorized(
    Error(Nil),
    Ok("unavailable-session"),
    "",
    backend,
    0,
  )
  |> should.equal(Error(Nil))
}

pub fn local_admin_bypass_requires_explicit_opt_in_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }

  floodgate.admin_access_authorized(
    True,
    Error(Nil),
    Error(Nil),
    "",
    backend,
    0,
  )
  |> should.be_ok
  |> should.be_true

  floodgate.admin_access_authorized(
    False,
    Error(Nil),
    Error(Nil),
    "",
    backend,
    0,
  )
  |> should.be_ok
  |> should.be_false
}
