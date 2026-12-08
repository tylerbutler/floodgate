//// Actor-backed in-memory implementation of the Floodgate storage boundary.
////
//// This backend is intentionally independent of ETS. It is useful for tests
//// and embedding, and proves that runtime consumers do not depend on ETS.

import floodgate/admin_auth.{type AdminSession, type AdminUser}
import floodgate/safe_call
import floodgate/store
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result

type State {
  State(
    documents: Dict(String, Bool),
    ops: Dict(#(String, Int), String),
    summaries: Dict(String, #(String, Int)),
    /// `#(topic, sha) → body`. Keyed by document topic, not tenant — objects
    /// belong to a document. See `store.Backend.put_object`.
    objects: Dict(#(String, String), String),
    refs: Dict(#(String, String), String),
    /// `tenant id → #(name, secret1, secret2)`, mirroring `shelf_store`'s
    /// table so the same `store.Backend` contract holds for both.
    tenants: Dict(String, #(String, String, String)),
    /// `github id → AdminUser`, mirroring `shelf_store`'s admin_users table.
    admin_users: Dict(String, AdminUser),
    /// `session id → AdminSession`, mirroring `shelf_store`'s admin_sessions
    /// table.
    admin_sessions: Dict(String, AdminSession),
  )
}

pub type Message {
  PutDocument(String, Subject(Nil))
  HasDocument(String, Subject(Bool))
  PutOp(String, Int, String, Subject(Nil))
  GetOps(String, Subject(List(#(Int, String))))
  PutSummary(String, String, Int, Subject(Nil))
  GetSummary(String, Subject(Result(#(String, Int), Nil)))
  PutObject(String, String, String, Subject(Nil))
  GetObject(String, String, Subject(Result(String, Nil)))
  PutRef(String, String, String, Subject(Nil))
  DeleteRef(String, String, Subject(Nil))
  CreateRef(String, String, String, Subject(Bool))
  GetRef(String, String, Subject(Result(String, Nil)))
  ListRefs(String, Subject(List(#(String, String))))
  CreateTenant(String, Subject(store.TenantWithSecrets))
  GetTenant(String, Subject(Result(store.TenantInfo, Nil)))
  GetTenantSecrets(String, Subject(Result(#(String, String), Nil)))
  RegenerateTenantSecret(String, store.TenantSlot, Subject(Result(String, Nil)))
  RegisterTenant(String, String, Subject(Nil))
  UnregisterTenant(String, Subject(Nil))
  TenantExists(String, Subject(Bool))
  ListTenants(Subject(List(store.TenantInfo)))
  PutAdminUser(AdminUser, Subject(Nil))
  GetAdminUser(String, Subject(Result(AdminUser, Nil)))
  AdminUserCount(Subject(Int))
  PutAdminSession(AdminSession, Subject(Nil))
  GetAdminSession(String, Subject(Result(AdminSession, Nil)))
  DeleteAdminSession(String, Subject(Nil))
}

/// Allocate a fresh name for a memory store actor.
pub fn new_name() -> process.Name(Message) {
  process.new_name("floodgate_memory_store")
}

/// Start the store actor under `name`.
pub fn start_named(
  name: process.Name(Message),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new(State(
    dict.new(),
    dict.new(),
    dict.new(),
    dict.new(),
    dict.new(),
    dict.new(),
    dict.new(),
    dict.new(),
  ))
  |> actor.on_message(handle)
  |> actor.named(name)
  |> actor.start
}

/// Supervisable child specification for the store actor.
///
/// Unlike `shelf_store`, this backend keeps everything in the actor's state, so
/// a restart starts from empty — there is nothing to rehydrate from. That is
/// still strictly better than the alternative: before this was supervised, the
/// actor's death left every `store.*` call in the runtime timing out forever
/// with nothing to restart it.
pub fn child_spec(
  name: process.Name(Message),
) -> supervision.ChildSpecification(Subject(Message)) {
  supervision.worker(fn() { start_named(name) })
}

/// A supervised in-memory backend: the actor is started by the runtime's
/// supervision tree, not here, so `store.supervise` must be applied to the tree
/// before anything calls into the backend.
pub fn supervised() -> store.Backend {
  from_name(new_name())
}

/// A supervised backend over the actor named `name`, which need not be running
/// yet. Callers that need to observe the actor itself — supervision tests —
/// allocate the name with `new_name` and keep it.
pub fn from_name(name: process.Name(Message)) -> store.Backend {
  backend(name, fn(builder) { static_supervisor.add(builder, child_spec(name)) })
}

/// An *unsupervised* in-memory backend, with the actor started eagerly. For
/// tests and embedding; a runtime should prefer `supervised`.
pub fn new() -> Result(store.Backend, actor.StartError) {
  let name = new_name()
  use _ <- result.try(start_named(name))
  Ok(backend(name, fn(builder) { builder }))
}

/// The storage boundary over the actor registered at `name`.
///
/// Every closure resolves the name at call time rather than capturing a
/// `Subject`, so a supervised restart — which produces a new pid — is invisible
/// to holders of this `Backend`.
fn backend(
  name: process.Name(Message),
  supervise: fn(static_supervisor.Builder) -> static_supervisor.Builder,
) -> store.Backend {
  let subject = fn() { process.named_subject(name) }

  store.Backend(
    supervise: supervise,
    open: fn() { process.subject_owner(subject()) |> result.map(fn(_) { Nil }) },
    put_document: fn(topic) { call(subject(), PutDocument(topic, _)) },
    has_document: fn(topic) { call(subject(), HasDocument(topic, _)) },
    put_op: fn(topic, sequence_number, contents) {
      call(subject(), PutOp(topic, sequence_number, contents, _))
    },
    get_ops: fn(topic) { call(subject(), GetOps(topic, _)) },
    put_summary: fn(topic, summary, sequence_number) {
      call(subject(), PutSummary(topic, summary, sequence_number, _))
    },
    get_summary: fn(topic) {
      call(subject(), GetSummary(topic, _))
      |> result.map_error(fn(_) { store.Unavailable })
      |> result.try(fn(value) {
        result.map_error(value, fn(_) { store.NotFound })
      })
    },
    put_object: fn(topic, sha, data) {
      call(subject(), PutObject(topic, sha, data, _))
    },
    get_object: fn(topic, sha) {
      call(subject(), GetObject(topic, sha, _))
      |> result.map_error(fn(_) { store.Unavailable })
      |> result.try(fn(value) {
        result.map_error(value, fn(_) { store.NotFound })
      })
    },
    put_ref: fn(tenant, ref, sha) {
      call(subject(), PutRef(tenant, ref, sha, _))
    },
    create_ref: fn(tenant, ref, sha) {
      call(subject(), CreateRef(tenant, ref, sha, _))
    },
    delete_ref: fn(tenant, ref) { call(subject(), DeleteRef(tenant, ref, _)) },
    get_ref: fn(tenant, ref) {
      call(subject(), GetRef(tenant, ref, _))
      |> result.map_error(fn(_) { store.Unavailable })
      |> result.try(fn(value) {
        result.map_error(value, fn(_) { store.NotFound })
      })
    },
    list_refs: fn(tenant) { call(subject(), ListRefs(tenant, _)) },
    create_tenant: fn(name) { call(subject(), CreateTenant(name, _)) },
    get_tenant: fn(id) {
      call(subject(), GetTenant(id, _))
      |> result.map_error(fn(_) { store.Unavailable })
      |> result.try(fn(value) {
        result.map_error(value, fn(_) { store.NotFound })
      })
    },
    get_tenant_secrets: fn(id) {
      call(subject(), GetTenantSecrets(id, _))
      |> result.map_error(fn(_) { store.Unavailable })
      |> result.try(fn(value) {
        result.map_error(value, fn(_) { store.NotFound })
      })
    },
    regenerate_tenant_secret: fn(id, slot) {
      call(subject(), RegenerateTenantSecret(id, slot, _))
      |> result.map_error(fn(_) { store.Unavailable })
      |> result.try(fn(value) {
        result.map_error(value, fn(_) { store.NotFound })
      })
    },
    register_tenant: fn(id, secret) {
      call(subject(), RegisterTenant(id, secret, _))
    },
    unregister_tenant: fn(id) { call(subject(), UnregisterTenant(id, _)) },
    tenant_exists: fn(id) { call(subject(), TenantExists(id, _)) },
    list_tenants: fn() { call(subject(), ListTenants) },
    put_admin_user: fn(user) { call(subject(), PutAdminUser(user, _)) },
    get_admin_user: fn(id) {
      call(subject(), GetAdminUser(id, _))
      |> result.map_error(fn(_) { store.Unavailable })
      |> result.try(fn(value) {
        result.map_error(value, fn(_) { store.NotFound })
      })
    },
    admin_user_count: fn() { call(subject(), AdminUserCount) },
    put_admin_session: fn(session) {
      call(subject(), PutAdminSession(session, _))
    },
    get_admin_session: fn(id) {
      call(subject(), GetAdminSession(id, _))
      |> result.map_error(fn(_) { store.Unavailable })
      |> result.try(fn(value) {
        result.map_error(value, fn(_) { store.NotFound })
      })
    },
    delete_admin_session: fn(id) { call(subject(), DeleteAdminSession(id, _)) },
  )
}

// Failure is not false absence. Reply ownership and monitor cleanup are shared
// with session/storage calls, including when a named store disappears.
fn call(
  subject: Subject(Message),
  make: fn(Subject(a)) -> Message,
) -> Result(a, Nil) {
  safe_call.call(subject, 1000, make) |> result.replace_error(Nil)
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    PutDocument(topic, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        State(..state, documents: dict.insert(state.documents, topic, True)),
      )
    }
    HasDocument(topic, reply) -> {
      process.send(reply, dict.has_key(state.documents, topic))
      actor.continue(state)
    }
    PutOp(topic, sequence_number, contents, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        State(
          ..state,
          ops: dict.insert(state.ops, #(topic, sequence_number), contents),
        ),
      )
    }
    GetOps(topic, reply) -> {
      let ops =
        state.ops
        |> dict.to_list
        |> list.filter_map(fn(entry) {
          let #(#(stored_topic, sequence_number), contents) = entry
          case stored_topic == topic {
            True -> Ok(#(sequence_number, contents))
            False -> Error(Nil)
          }
        })
      process.send(reply, ops)
      actor.continue(state)
    }
    PutSummary(topic, summary, sequence_number, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        State(
          ..state,
          summaries: dict.insert(state.summaries, topic, #(
            summary,
            sequence_number,
          )),
        ),
      )
    }
    GetSummary(topic, reply) -> {
      process.send(reply, dict.get(state.summaries, topic))
      actor.continue(state)
    }
    PutObject(topic, sha, data, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        State(..state, objects: dict.insert(state.objects, #(topic, sha), data)),
      )
    }
    GetObject(topic, sha, reply) -> {
      process.send(reply, dict.get(state.objects, #(topic, sha)))
      actor.continue(state)
    }
    PutRef(tenant, ref, sha, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        State(..state, refs: dict.insert(state.refs, #(tenant, ref), sha)),
      )
    }
    DeleteRef(tenant, ref, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        State(..state, refs: dict.delete(state.refs, #(tenant, ref))),
      )
    }
    CreateRef(tenant, ref, sha, reply) -> {
      let key = #(tenant, ref)
      case dict.has_key(state.refs, key) {
        True -> {
          process.send(reply, False)
          actor.continue(state)
        }
        False -> {
          process.send(reply, True)
          actor.continue(
            State(..state, refs: dict.insert(state.refs, key, sha)),
          )
        }
      }
    }
    GetRef(tenant, ref, reply) -> {
      process.send(reply, dict.get(state.refs, #(tenant, ref)))
      actor.continue(state)
    }
    ListRefs(tenant, reply) -> {
      let refs =
        state.refs
        |> dict.to_list
        |> list.filter_map(fn(entry) {
          let #(#(stored_tenant, ref), sha) = entry
          case stored_tenant == tenant {
            True -> Ok(#(ref, sha))
            False -> Error(Nil)
          }
        })
      process.send(reply, refs)
      actor.continue(state)
    }
    CreateTenant(name, reply) -> {
      let id = store.generate_tenant_id()
      let secret1 = store.generate_tenant_secret()
      let secret2 = store.generate_tenant_secret()
      process.send(
        reply,
        store.TenantWithSecrets(id:, name:, secret1:, secret2:),
      )
      actor.continue(
        State(
          ..state,
          tenants: dict.insert(state.tenants, id, #(name, secret1, secret2)),
        ),
      )
    }
    GetTenant(id, reply) -> {
      let result = case dict.get(state.tenants, id) {
        Error(Nil) -> Error(Nil)
        Ok(#(name, _secret1, _secret2)) -> Ok(store.TenantInfo(id:, name:))
      }
      process.send(reply, result)
      actor.continue(state)
    }
    GetTenantSecrets(id, reply) -> {
      let result = case dict.get(state.tenants, id) {
        Error(Nil) -> Error(Nil)
        Ok(#(_name, secret1, secret2)) -> Ok(#(secret1, secret2))
      }
      process.send(reply, result)
      actor.continue(state)
    }
    RegenerateTenantSecret(id, slot, reply) -> {
      case dict.get(state.tenants, id) {
        Error(Nil) -> {
          process.send(reply, Error(Nil))
          actor.continue(state)
        }
        Ok(#(name, secret1, secret2)) -> {
          let new_secret = store.generate_tenant_secret()
          let updated = case slot {
            store.Slot1 -> #(name, new_secret, secret2)
            store.Slot2 -> #(name, secret1, new_secret)
          }
          process.send(reply, Ok(new_secret))
          actor.continue(
            State(..state, tenants: dict.insert(state.tenants, id, updated)),
          )
        }
      }
    }
    RegisterTenant(id, secret, reply) -> {
      let data = #(id, secret, store.generate_tenant_secret())
      process.send(reply, Nil)
      actor.continue(
        State(..state, tenants: dict.insert(state.tenants, id, data)),
      )
    }
    UnregisterTenant(id, reply) -> {
      process.send(reply, Nil)
      actor.continue(State(..state, tenants: dict.delete(state.tenants, id)))
    }
    TenantExists(id, reply) -> {
      process.send(reply, dict.has_key(state.tenants, id))
      actor.continue(state)
    }
    ListTenants(reply) -> {
      let tenants =
        state.tenants
        |> dict.to_list
        |> list.map(fn(entry) {
          let #(id, #(name, _secret1, _secret2)) = entry
          store.TenantInfo(id:, name:)
        })
      process.send(reply, tenants)
      actor.continue(state)
    }
    PutAdminUser(user, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        State(
          ..state,
          admin_users: dict.insert(state.admin_users, user.id, user),
        ),
      )
    }
    GetAdminUser(id, reply) -> {
      process.send(reply, dict.get(state.admin_users, id))
      actor.continue(state)
    }
    AdminUserCount(reply) -> {
      process.send(reply, dict.size(state.admin_users))
      actor.continue(state)
    }
    PutAdminSession(session, reply) -> {
      let sessions =
        dict.filter(state.admin_sessions, fn(_id, stored) {
          stored.expires_at > session.created_at
        })
      process.send(reply, Nil)
      actor.continue(
        State(
          ..state,
          admin_sessions: dict.insert(sessions, session.id, session),
        ),
      )
    }
    GetAdminSession(id, reply) -> {
      process.send(reply, dict.get(state.admin_sessions, id))
      actor.continue(state)
    }
    DeleteAdminSession(id, reply) -> {
      process.send(reply, Nil)
      actor.continue(
        State(..state, admin_sessions: dict.delete(state.admin_sessions, id)),
      )
    }
  }
}
