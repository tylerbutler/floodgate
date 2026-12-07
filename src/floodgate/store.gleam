//// Typed storage boundary for documents, ops, summaries, Historian data, and
//// tenants.
////
//// A backend is a value, rather than a process-global selection, so a complete
//// Floodgate runtime can be constructed from any implementation. Concrete
//// backends: `floodgate/shelf_store` (shelf typed ETS + DETS, the default) and
//// `floodgate/memory_store` (actor-backed, for tests).
////
//// Tenants ride the same backend selection as documents rather than a
//// separate store: `FLOODGATE_STORAGE_BACKEND=shelf` persists tenants and
//// their secrets in DETS alongside documents, `memory` keeps them in the same
//// ephemeral actor used by tests. That is what lets the startup tenant
//// (`ensure_startup_tenant`) survive a restart on the persistent backend while
//// still starting fresh in tests, with no second storage subsystem to wire up.

import floodgate/admin_auth.{type AdminSession, type AdminUser}
import gleam/bit_array
import gleam/crypto
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/result
import gleam/string

/// A tenant without its secrets — the shape returned by list/get, matching
/// levee's `Auth.TenantSecrets.TenantInfo`.
pub type TenantInfo {
  TenantInfo(id: String, name: String)
}

/// A tenant with both secret slots — returned only on create and single-tenant
/// show, never from the list endpoint.
pub type TenantWithSecrets {
  TenantWithSecrets(id: String, name: String, secret1: String, secret2: String)
}

/// Which of a tenant's two rotating secret slots to regenerate.
pub type TenantSlot {
  Slot1
  Slot2
}

/// A missing key is distinct from a failed storage operation.
pub type ReadError {
  NotFound
  Unavailable
}

pub type Backend {
  Backend(
    /// Add whatever processes this backend needs to the runtime's supervision
    /// tree. Identity for a backend that owns no process.
    ///
    /// The field is a builder transform rather than a child specification
    /// because `ChildSpecification` is parameterized on the child's own subject
    /// type, which differs per backend; a transform erases that difference
    /// without giving up the supervisor's type safety at the `add` site.
    supervise: fn(static_supervisor.Builder) -> static_supervisor.Builder,
    open: fn() -> Result(Nil, Nil),
    put_document: fn(String) -> Result(Nil, Nil),
    has_document: fn(String) -> Result(Bool, Nil),
    put_op: fn(String, Int, String) -> Result(Nil, Nil),
    get_ops: fn(String) -> Result(List(#(Int, String)), Nil),
    put_summary: fn(String, String, Int) -> Result(Nil, Nil),
    get_summary: fn(String) -> Result(#(String, Int), ReadError),
    /// The Git adapter chooses the key namespace: document topic for commits,
    /// tenant for shared blobs and trees.
    put_object: fn(String, String, String) -> Result(Nil, Nil),
    get_object: fn(String, String) -> Result(String, ReadError),
    put_ref: fn(String, String, String) -> Result(Nil, Nil),
    create_ref: fn(String, String, String) -> Result(Bool, Nil),
    delete_ref: fn(String, String) -> Result(Nil, Nil),
    get_ref: fn(String, String) -> Result(String, ReadError),
    list_refs: fn(String) -> Result(List(#(String, String)), Nil),
    create_tenant: fn(String) -> Result(TenantWithSecrets, Nil),
    get_tenant: fn(String) -> Result(TenantInfo, ReadError),
    get_tenant_secrets: fn(String) -> Result(#(String, String), ReadError),
    regenerate_tenant_secret: fn(String, TenantSlot) ->
      Result(String, ReadError),
    register_tenant: fn(String, String) -> Result(Nil, Nil),
    unregister_tenant: fn(String) -> Result(Nil, Nil),
    tenant_exists: fn(String) -> Result(Bool, Nil),
    list_tenants: fn() -> Result(List(TenantInfo), Nil),
    /// Admin users/sessions for the GitHub-OAuth-backed admin UI session —
    /// see `floodgate/admin_auth` for the pure construction/decision logic and
    /// `floodgate.gleam`'s OAuth callback handling for how these are called.
    /// Keyed by GitHub's own numeric user id (see `AdminUser.id`'s doc
    /// comment), so there is no separate reverse-index table the way
    /// `tenants` needs none either.
    put_admin_user: fn(AdminUser) -> Result(Nil, Nil),
    get_admin_user: fn(String) -> Result(AdminUser, ReadError),
    admin_user_count: fn() -> Result(Int, Nil),
    put_admin_session: fn(AdminSession) -> Result(Nil, Nil),
    get_admin_session: fn(String) -> Result(AdminSession, ReadError),
    delete_admin_session: fn(String) -> Result(Nil, Nil),
  )
}

/// Add the backend's own processes to a supervision tree under construction.
pub fn supervise(
  builder: static_supervisor.Builder,
  backend: Backend,
) -> static_supervisor.Builder {
  backend.supervise(builder)
}

pub fn open(backend: Backend) -> Result(Nil, Nil) {
  backend.open()
}

/// Start a runtime tree without letting a failed `start_link` kill its caller.
///
/// The returned pid owns the tree's lifetime. It traps exits in its own
/// process, never in the caller, and shuts the tree down when its caller exits.
/// A failed initialization exits normally after returning a typed error.
pub fn start_supervisor(
  builder: static_supervisor.Builder,
) -> Result(actor.Started(static_supervisor.Supervisor), actor.StartError) {
  start_owned(fn() { static_supervisor.start(builder) })
}

/// Isolate linked component startup and tie its lifetime to this caller.
///
/// The initializer runs with trapped exits in a separate owner, not the caller.
/// Other lifetime-owned components started there also stop if initialization
/// fails normally. On success, the returned pid is the lifetime owner's pid.
pub fn start_owned(
  initialise: fn() -> Result(actor.Started(data), actor.StartError),
) -> Result(actor.Started(data), actor.StartError) {
  let parent = process.self()
  actor.new_with_initialiser(10_000, fn(_self) {
    process.trap_exits(True)
    use started <- result.try(initialise() |> result.map_error(string.inspect))
    let selector =
      process.new_selector()
      |> process.select_trapped_exits(fn(exit) { exit })
    actor.initialised(started.pid)
    |> actor.selecting(selector)
    |> actor.returning(started.data)
    |> Ok
  })
  |> actor.on_message(fn(child, exit) {
    case exit.pid == child {
      True ->
        case exit.reason {
          process.Normal -> actor.stop()
          process.Killed | process.Abnormal(_) ->
            actor.stop_abnormal(
              "Owned component exited: " <> string.inspect(exit.reason),
            )
        }
      False -> {
        let monitor = process.monitor(child)
        process.unlink(child)
        process.send_abnormal_exit(child, atom.create("shutdown"))
        let _ =
          process.new_selector()
          |> process.select_specific_monitor(monitor, fn(down) { down })
          |> process.selector_receive_forever
        process.demonitor_process(monitor)
        case exit.pid == parent {
          True -> actor.stop()
          False ->
            actor.stop_abnormal(
              "Linked component exited: " <> string.inspect(exit.reason),
            )
        }
      }
    }
  })
  |> actor.start
}

/// The prefix every document topic carries. Also the Phoenix channel topic
/// prefix, which is why the two cannot drift.
pub const topic_prefix = "document:"

/// The storage key for a document. Everything document-scoped — the marker,
/// ops, the summary pointer, and commits — is keyed by this, so it is the
/// single place the `{tenant, document}` pair becomes one identifier.
pub fn topic(tenant: String, document_id: String) -> String {
  topic_prefix <> tenant <> ":" <> document_id
}

pub fn put_document(backend: Backend, topic: String) -> Result(Nil, Nil) {
  backend.put_document(topic)
}

pub fn has_document(backend: Backend, topic: String) -> Result(Bool, Nil) {
  backend.has_document(topic)
}

pub fn put_op(
  backend: Backend,
  topic: String,
  sequence_number: Int,
  contents: String,
) -> Result(Nil, Nil) {
  backend.put_op(topic, sequence_number, contents)
}

/// Operations are always returned in sequence order, independent of backend.
pub fn get_ops(
  backend: Backend,
  topic: String,
) -> Result(List(#(Int, String)), Nil) {
  backend.get_ops(topic)
  |> result.map(list.sort(_, fn(left, right) { int.compare(left.0, right.0) }))
}

pub fn put_summary(
  backend: Backend,
  topic: String,
  handle: String,
  sequence_number: Int,
) -> Result(Nil, Nil) {
  backend.put_summary(topic, handle, sequence_number)
}

/// The latest summary pointer, or `NotFound` when it has never been summarized.
/// Storage failures and malformed stored pointers return `Unavailable`.
pub fn get_summary(
  backend: Backend,
  topic: String,
) -> Result(#(String, Int), ReadError) {
  backend.get_summary(topic)
}

pub fn put_object(
  backend: Backend,
  topic: String,
  sha: String,
  data: String,
) -> Result(Nil, Nil) {
  backend.put_object(topic, sha, data)
}

pub fn get_object(
  backend: Backend,
  topic: String,
  sha: String,
) -> Result(String, ReadError) {
  backend.get_object(topic, sha)
}

pub fn put_ref(
  backend: Backend,
  tenant: String,
  ref: String,
  sha: String,
) -> Result(Nil, Nil) {
  backend.put_ref(tenant, ref, sha)
}

/// Create a ref only if absent. `Ok(False)` means it already exists, even with
/// the same sha; `Error(Nil)` means storage itself failed.
pub fn create_ref(
  backend: Backend,
  tenant: String,
  ref: String,
  sha: String,
) -> Result(Bool, Nil) {
  backend.create_ref(tenant, ref, sha)
}

pub fn get_ref(
  backend: Backend,
  tenant: String,
  ref: String,
) -> Result(String, ReadError) {
  backend.get_ref(tenant, ref)
}

pub fn delete_ref(
  backend: Backend,
  tenant: String,
  ref: String,
) -> Result(Nil, Nil) {
  backend.delete_ref(tenant, ref)
}

/// References are always returned in path order, independent of backend.
pub fn list_refs(
  backend: Backend,
  tenant: String,
) -> Result(List(#(String, String)), Nil) {
  backend.list_refs(tenant)
  |> result.map(
    list.sort(_, fn(left, right) { string.compare(left.0, right.0) }),
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// Tenants
// ─────────────────────────────────────────────────────────────────────────────

/// Create a tenant with a server-generated id and two server-generated
/// secrets, matching levee's `Auth.TenantSecrets.create_tenant/1`.
pub fn create_tenant(
  backend: Backend,
  name: String,
) -> Result(TenantWithSecrets, Nil) {
  backend.create_tenant(name)
}

/// Tenant info (id, name) without secrets — the shape the list endpoint uses.
pub fn get_tenant(
  backend: Backend,
  id: String,
) -> Result(TenantInfo, ReadError) {
  backend.get_tenant(id)
}

/// Both secret slots for a tenant, `#(secret1, secret2)`. Both verify a JWT;
/// only `secret1` is used to mint one.
pub fn get_tenant_secrets(
  backend: Backend,
  id: String,
) -> Result(#(String, String), ReadError) {
  backend.get_tenant_secrets(id)
}

/// Replace one secret slot with a freshly generated value, leaving the other
/// slot untouched. Returns the new secret.
pub fn regenerate_tenant_secret(
  backend: Backend,
  id: String,
  slot: TenantSlot,
) -> Result(String, ReadError) {
  backend.regenerate_tenant_secret(id, slot)
}

/// Register (or overwrite) a tenant with an explicit id and secret, e.g. the
/// `FLOODGATE_TENANT_ID`/`FLOODGATE_JWT_SECRET` startup path. `secret` becomes
/// slot 1; slot 2 is freshly generated. Matches levee's
/// `Auth.TenantSecrets.register_tenant/2` shape — see `ensure_startup_tenant`
/// for the idempotent seed most callers want instead.
pub fn register_tenant(
  backend: Backend,
  id: String,
  secret: String,
) -> Result(Nil, Nil) {
  backend.register_tenant(id, secret)
}

/// Remove a tenant's registration. Deliberately narrow: this only forgets the
/// tenant's id/name/secrets, never touches documents, ops, summaries, or git
/// objects stored under that tenant id — matching levee's
/// `Auth.TenantSecrets.unregister_tenant/1`, which does not cascade either.
pub fn unregister_tenant(backend: Backend, id: String) -> Result(Nil, Nil) {
  backend.unregister_tenant(id)
}

pub fn tenant_exists(backend: Backend, id: String) -> Result(Bool, Nil) {
  backend.tenant_exists(id)
}

/// All tenants (id, name), independent of backend order.
pub fn list_tenants(backend: Backend) -> Result(List(TenantInfo), Nil) {
  backend.list_tenants()
  |> result.map(
    list.sort(_, fn(left, right) { string.compare(left.id, right.id) }),
  )
}

/// Idempotently seed the startup tenant from `FLOODGATE_TENANT_ID` /
/// `FLOODGATE_JWT_SECRET`: create it if it does not already exist, otherwise
/// leave it untouched.
///
/// This is what keeps existing deployments, clients, tests, docker, and parity
/// suites working unchanged on the persistent shelf backend: the first boot
/// against a data directory creates the tenant with `secret1` equal to
/// `jwt_secret`, and every later boot against the *same* directory finds it
/// already registered and does nothing — so a secret rotated afterwards
/// through the admin API (or a second slot populated by `create_tenant`)
/// survives a restart instead of being silently overwritten by the env var. On
/// the memory backend there is nothing to find on any boot, so this always
/// creates. To rotate the startup tenant's own secret deliberately, use the
/// admin API (`POST /api/tenants/:id/secrets/1`) rather than editing the env
/// var and restarting — this function will not pick the change up once the
/// tenant already exists.
pub fn ensure_startup_tenant(
  backend: Backend,
  tenant_id: String,
  jwt_secret: String,
) -> Result(Nil, Nil) {
  case tenant_exists(backend, tenant_id) {
    Ok(True) -> Ok(Nil)
    Error(Nil) -> Error(Nil)
    Ok(False) -> register_tenant(backend, tenant_id, jwt_secret)
  }
}

/// A URL-safe random tenant id. 9 bytes (72 bits of entropy) is enough that
/// backends do not need to check for collisions against existing ids.
pub fn generate_tenant_id() -> String {
  crypto.strong_random_bytes(9) |> bit_array.base16_encode |> string.lowercase
}

/// A cryptographically secure hex secret, matching levee's
/// `Auth.TenantSecrets.generate_secret/0` shape (32 bytes, lowercase hex).
pub fn generate_tenant_secret() -> String {
  crypto.strong_random_bytes(32) |> bit_array.base16_encode |> string.lowercase
}

// ─────────────────────────────────────────────────────────────────────────────
// Admin users/sessions — the GitHub-OAuth-backed admin UI session. See
// `floodgate/admin_auth` for how `AdminUser`/`AdminSession` values are built
// and how the GitHub allow-list decision is made; this boundary only
// stores and retrieves whatever it is given.
// ─────────────────────────────────────────────────────────────────────────────

/// Persist an admin user, keyed by `user.id` (GitHub's own numeric user id) —
/// overwrites any existing row for that id.
pub fn put_admin_user(backend: Backend, user: AdminUser) -> Result(Nil, Nil) {
  backend.put_admin_user(user)
}

/// Look up an admin user by GitHub id (`AdminUser.id`).
pub fn get_admin_user(
  backend: Backend,
  github_id: String,
) -> Result(AdminUser, ReadError) {
  backend.get_admin_user(github_id)
}

/// How many admin users are registered.
pub fn admin_user_count(backend: Backend) -> Result(Int, Nil) {
  backend.admin_user_count()
}

/// Persist an admin session, keyed by `session.id` (the opaque bearer
/// token/cookie value) — overwrites any existing row for that id.
pub fn put_admin_session(
  backend: Backend,
  session: AdminSession,
) -> Result(Nil, Nil) {
  backend.put_admin_session(session)
}

/// Look up an admin session by its opaque id. Callers still need to check
/// `admin_auth.session_valid` — a stored session past its `expires_at` is not
/// itself removed until an explicit `delete_admin_session` (e.g. logout),
/// matching how tenant secrets are looked up without deleting on read.
pub fn get_admin_session(
  backend: Backend,
  session_id: String,
) -> Result(AdminSession, ReadError) {
  backend.get_admin_session(session_id)
}

/// Delete an admin session — logout, or an operator revoking access.
pub fn delete_admin_session(
  backend: Backend,
  session_id: String,
) -> Result(Nil, Nil) {
  backend.delete_admin_session(session_id)
}
