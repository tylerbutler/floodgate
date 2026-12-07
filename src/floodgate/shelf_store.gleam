//// Shelf-backed implementation of the Floodgate storage boundary.
////
//// Replaces the hand-written `floodgate_store_ffi` raw-ETS backend with
//// `shelf` (typed ETS + DETS) — the same library `levee_storage` uses. This is
//// deliberately independent of `levee_storage`: Floodgate keeps its own
//// topic/tenant key model and its `store.Backend` closure seam, so the two
//// server stacks stay decoupled (ADR-004).
////
//// Tables are opened in `WriteThrough` mode so writes reach DETS immediately
//// and survive restarts without a save lifecycle. (levee_storage uses
//// `WriteBack` + a GenServer that calls `save`/`close`; Floodgate has no such
//// storage process, so WriteThrough delivers the same durability guarantee.)
////
//// Shared tables keep shelf's `protected` ETS access: callers read directly,
//// but the owner serializes all mutations, including read-modify-write.
//// Ref and index writes are ordered, not transactional; a partial write
//// returns an error, and startup repairs missing index entries.
////
//// Only data that is *not* document-scoped lives in the shared tables below.
//// A document's own marker, ops, summary pointer, and git objects live in one
//// DETS file per document — see `floodgate/document_store` for why, and for the
//// ownership and lifetime rules that come with it.

import floodgate/admin_auth.{
  type AdminSession, type AdminUser, AdminSession, AdminUser,
}
import floodgate/document_store.{type DocumentStore}
import floodgate/safe_call
import floodgate/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/set as gleam_set
import gleam/string
import shelf
import shelf/bag.{type PBag}
import shelf/set.{type PSet}

const retry_attempts = 500

const retry_delay_ms = 10

type Tables {
  Tables(
    refs: PSet(#(String, String), String),
    /// `tenant → ref`, the same index for `list_refs`.
    refs_index: PBag(String, String),
    /// `tenant id → #(name, secret1, secret2)`. Small (one row per tenant),
    /// so — unlike ops/refs — a full-table scan for `list_tenants` needs no
    /// index.
    tenants: PSet(String, #(String, String, String)),
    /// `github id → #(github_username, display_name, email, created_at)` —
    /// the admin UI's OAuth-backed user accounts. Keyed directly by GitHub's
    /// own numeric user id, so — like `tenants` — no reverse index is needed.
    admin_users: PSet(String, #(String, String, String, Int)),
    /// `session id → #(user_id, created_at, expires_at)` — the admin UI's
    /// opaque bearer/cookie sessions.
    admin_sessions: PSet(String, #(String, Int, Int)),
  )
}

pub type Message {
  Ping(process.Subject(Nil))
  PutRef(String, String, String, process.Subject(Result(Nil, shelf.ShelfError)))
  CreateRef(
    String,
    String,
    String,
    process.Subject(Result(Bool, shelf.ShelfError)),
  )
  DeleteRef(String, String, process.Subject(Result(Nil, shelf.ShelfError)))
  RegisterTenant(
    String,
    String,
    String,
    String,
    process.Subject(Result(Nil, shelf.ShelfError)),
  )
  RegenerateTenantSecret(
    String,
    store.TenantSlot,
    String,
    process.Subject(Result(String, shelf.ShelfError)),
  )
  UnregisterTenant(String, process.Subject(Result(Nil, shelf.ShelfError)))
  PutAdminUser(AdminUser, process.Subject(Result(Nil, shelf.ShelfError)))
  PutAdminSession(AdminSession, process.Subject(Result(Nil, shelf.ShelfError)))
  DeleteAdminSession(String, process.Subject(Result(Nil, shelf.ShelfError)))
}

pub fn new_name() -> process.Name(Message) {
  process.new_name("floodgate_shelf_store")
}

pub fn start_named(
  name: process.Name(Message),
  data_directory: String,
) -> Result(actor.Started(process.Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    use Nil <- result.try(ensure_directory(data_directory))
    use tables <- result.try(
      open_tables(data_directory) |> result.map_error(string.inspect),
    )
    use Nil <- result.try(case backfill_indexes(tables) {
      Ok(Nil) -> Ok(Nil)
      Error(error) -> {
        close_tables(tables)
        Error(string.inspect(error))
      }
    })
    publish_tables(name, tables)
    actor.initialised(tables)
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.named(name)
  |> actor.start
}

pub fn child_spec(
  name: process.Name(Message),
  data_directory: String,
) -> supervision.ChildSpecification(process.Subject(Message)) {
  supervision.worker(fn() { start_named(name, data_directory) })
}

/// Start both stores eagerly under a tree owned by the embedding caller.
/// Its normal exit also stops the table owners; runtimes use `supervised`.
pub fn new(data_directory: String) -> Result(store.Backend, actor.StartError) {
  let name = new_name()
  let document_store = document_store.new(data_directory)
  use _ <- result.try(
    static_supervisor.new(static_supervisor.OneForAll)
    |> static_supervisor.add(child_spec(name, data_directory))
    |> document_store.supervise(document_store)
    |> store.start_supervisor,
  )
  Ok(backend(name, document_store, fn(builder) { builder }))
}

/// A shelf backend whose shared table owner and per-document store are both
/// part of the runtime supervision tree.
pub fn supervised(data_directory: String) -> store.Backend {
  from_name(new_name(), data_directory)
}

/// A supervised shelf backend with an explicit shared-table owner name.
pub fn from_name(
  name: process.Name(Message),
  data_directory: String,
) -> store.Backend {
  let document_store = document_store.new(data_directory)
  backend(name, document_store, fn(builder) {
    builder
    |> static_supervisor.add(child_spec(name, data_directory))
    |> document_store.supervise(document_store)
  })
}

/// Build the storage boundary over shared tables and the document store.
fn backend(
  name: process.Name(Message),
  document_store: DocumentStore,
  supervise: fn(static_supervisor.Builder) -> static_supervisor.Builder,
) -> store.Backend {
  let resolve = fn() { lookup_tables(name) }
  store.Backend(
    supervise: supervise,
    open: fn() { resolve() |> result.map(fn(_) { Nil }) },
    put_document: fn(topic) { document_store.put_marker(document_store, topic) },
    has_document: fn(topic) { document_store.has_marker(document_store, topic) },
    put_op: fn(topic, sequence_number, contents) {
      document_store.put_op(document_store, topic, sequence_number, contents)
    },
    get_ops: fn(topic) { document_store.get_ops(document_store, topic) },
    put_summary: fn(topic, handle, sequence_number) {
      document_store.put_summary(document_store, topic, handle, sequence_number)
    },
    get_summary: fn(topic) { document_store.get_summary(document_store, topic) },
    put_object: fn(topic, sha, data) {
      document_store.put_object(document_store, topic, sha, data)
    },
    get_object: fn(topic, sha) {
      document_store.get_object(document_store, topic, sha)
    },
    put_ref: fn(tenant, ref, sha) {
      write(name, PutRef(tenant, ref, sha, _))
      |> result.replace_error(Nil)
    },
    create_ref: fn(tenant, ref, sha) {
      write(name, CreateRef(tenant, ref, sha, _))
      |> result.replace_error(Nil)
    },
    delete_ref: fn(tenant, ref) {
      write(name, DeleteRef(tenant, ref, _))
      |> result.replace_error(Nil)
    },
    get_ref: fn(tenant, ref) {
      optional(
        run(resolve, fn(tables) {
          set.lookup(from: tables.refs, key: #(tenant, ref))
        }),
      )
    },
    list_refs: fn(tenant) {
      run(resolve, fn(tables) { list_refs(tables, tenant) })
      |> result.replace_error(Nil)
    },
    create_tenant: fn(tenant_name) {
      let id = store.generate_tenant_id()
      let secret1 = store.generate_tenant_secret()
      let secret2 = store.generate_tenant_secret()
      use Nil <- result.try(
        write(name, RegisterTenant(id, tenant_name, secret1, secret2, _))
        |> result.replace_error(Nil),
      )
      Ok(store.TenantWithSecrets(id:, name: tenant_name, secret1:, secret2:))
    },
    get_tenant: fn(id) {
      run(resolve, fn(tables) { set.lookup(from: tables.tenants, key: id) })
      |> result.map(fn(data) { store.TenantInfo(id:, name: data.0) })
      |> optional
    },
    get_tenant_secrets: fn(id) {
      run(resolve, fn(tables) { set.lookup(from: tables.tenants, key: id) })
      |> result.map(fn(data) { #(data.1, data.2) })
      |> optional
    },
    regenerate_tenant_secret: fn(id, slot) {
      let new_secret = store.generate_tenant_secret()
      write(name, RegenerateTenantSecret(id, slot, new_secret, _))
      |> optional
    },
    register_tenant: fn(id, secret) {
      use Nil <- result.try(
        write(name, RegisterTenant(
          id,
          id,
          secret,
          store.generate_tenant_secret(),
          _,
        ))
        |> result.replace_error(Nil),
      )
      Ok(Nil)
    },
    unregister_tenant: fn(id) {
      use Nil <- result.try(
        write(name, UnregisterTenant(id, _))
        |> result.replace_error(Nil),
      )
      Ok(Nil)
    },
    tenant_exists: fn(id) {
      run(resolve, fn(tables) { set.member(of: tables.tenants, key: id) })
      |> result.replace_error(Nil)
    },
    list_tenants: fn() {
      use tenants <- result.try(
        run(resolve, fn(tables) { set.to_list(from: tables.tenants) })
        |> result.replace_error(Nil),
      )
      Ok(
        tenants
        |> list.map(fn(entry) {
          let #(id, data) = entry
          store.TenantInfo(id:, name: data.0)
        }),
      )
    },
    put_admin_user: fn(user) {
      use Nil <- result.try(
        write(name, PutAdminUser(user, _))
        |> result.replace_error(Nil),
      )
      Ok(Nil)
    },
    get_admin_user: fn(id) {
      run(resolve, fn(tables) { set.lookup(from: tables.admin_users, key: id) })
      |> result.map(fn(data) {
        let #(github_username, display_name, email, created_at) = data
        AdminUser(id:, github_username:, display_name:, email:, created_at:)
      })
      |> optional
    },
    admin_user_count: fn() {
      run(resolve, fn(tables) { set.size(of: tables.admin_users) })
      |> result.replace_error(Nil)
    },
    put_admin_session: fn(session) {
      use Nil <- result.try(
        write(name, PutAdminSession(session, _))
        |> result.replace_error(Nil),
      )
      Ok(Nil)
    },
    get_admin_session: fn(id) {
      run(resolve, fn(tables) {
        set.lookup(from: tables.admin_sessions, key: id)
      })
      |> result.map(fn(data) {
        let #(user_id, created_at, expires_at) = data
        AdminSession(id:, user_id:, created_at:, expires_at:)
      })
      |> optional
    },
    delete_admin_session: fn(id) {
      use Nil <- result.try(
        write(name, DeleteAdminSession(id, _))
        |> result.replace_error(Nil),
      )
      Ok(Nil)
    },
  )
}

fn handle(tables: Tables, message: Message) -> actor.Next(Tables, Message) {
  case message {
    Ping(reply) -> process.send(reply, Nil)
    PutRef(tenant, ref, sha, reply) -> {
      let written = {
        use Nil <- result.try(set.insert(tables.refs, #(tenant, ref), sha))
        bag.insert(tables.refs_index, tenant, ref)
      }
      process.send(reply, written)
    }
    CreateRef(tenant, ref, sha, reply) -> {
      let created = case set.insert_new(tables.refs, #(tenant, ref), sha) {
        Ok(Nil) ->
          bag.insert(tables.refs_index, tenant, ref)
          |> result.map(fn(_) { True })
        Error(shelf.KeyAlreadyPresent) -> Ok(False)
        Error(error) -> Error(error)
      }
      process.send(reply, created)
    }
    DeleteRef(tenant, ref, reply) -> {
      let deleted = {
        use Nil <- result.try(set.delete_key(tables.refs, #(tenant, ref)))
        bag.delete_object(tables.refs_index, tenant, ref)
      }
      process.send(reply, deleted)
    }
    RegisterTenant(id, name, secret1, secret2, reply) ->
      process.send(
        reply,
        set.insert(tables.tenants, id, #(name, secret1, secret2)),
      )
    RegenerateTenantSecret(id, slot, new_secret, reply) -> {
      let rotated = {
        use data <- result.try(set.lookup(tables.tenants, id))
        let #(name, secret1, secret2) = data
        let updated = case slot {
          store.Slot1 -> #(name, new_secret, secret2)
          store.Slot2 -> #(name, secret1, new_secret)
        }
        set.insert(tables.tenants, id, updated)
        |> result.map(fn(_) { new_secret })
      }
      process.send(reply, rotated)
    }
    UnregisterTenant(id, reply) ->
      process.send(reply, set.delete_key(tables.tenants, id))
    PutAdminUser(user, reply) ->
      process.send(
        reply,
        set.insert(tables.admin_users, user.id, #(
          user.github_username,
          user.display_name,
          user.email,
          user.created_at,
        )),
      )
    PutAdminSession(session, reply) -> {
      let written = {
        use Nil <- result.try(prune_admin_sessions(tables, session.created_at))
        set.insert(tables.admin_sessions, session.id, #(
          session.user_id,
          session.created_at,
          session.expires_at,
        ))
      }
      process.send(reply, written)
    }
    DeleteAdminSession(id, reply) ->
      process.send(reply, set.delete_key(tables.admin_sessions, id))
  }
  actor.continue(tables)
}

fn prune_admin_sessions(
  tables: Tables,
  now: Int,
) -> Result(Nil, shelf.ShelfError) {
  use sessions <- result.try(set.to_list(tables.admin_sessions))
  let expired = list.filter(sessions, fn(entry) { entry.1.2 <= now })
  use Nil <- result.try(
    list.try_each(expired, fn(entry) {
      set.delete_key(tables.admin_sessions, entry.0)
    }),
  )
  case expired {
    [] -> Ok(Nil)
    [_, ..] -> set.sync(tables.admin_sessions)
  }
}

fn write(
  name: process.Name(Message),
  make: fn(process.Subject(Result(a, shelf.ShelfError))) -> Message,
) -> Result(a, shelf.ShelfError) {
  write_attempt(name, make, retry_attempts)
}

fn write_attempt(
  name: process.Name(Message),
  make: fn(process.Subject(Result(a, shelf.ShelfError))) -> Message,
  attempts: Int,
) -> Result(a, shelf.ShelfError) {
  case safe_call.call(process.named_subject(name), 5000, make) {
    Ok(result) -> result
    // Unavailable means nothing was sent. Never replay a dispatched mutation,
    // including a partial ref/index write, timeout, or owner exit.
    Error(safe_call.Unavailable) if attempts > 0 -> {
      process.sleep(retry_delay_ms)
      write_attempt(name, make, attempts - 1)
    }
    Error(_) -> Error(shelf.TableClosed)
  }
}

fn run(
  resolve: fn() -> Result(Tables, Nil),
  operation: fn(Tables) -> Result(a, shelf.ShelfError),
) -> Result(a, shelf.ShelfError) {
  run_attempt(resolve, operation, retry_attempts)
}

fn run_attempt(
  resolve: fn() -> Result(Tables, Nil),
  operation: fn(Tables) -> Result(a, shelf.ShelfError),
  attempts: Int,
) -> Result(a, shelf.ShelfError) {
  case resolve() {
    Ok(tables) ->
      case operation(tables) {
        Error(shelf.TableClosed) -> retry(resolve, operation, attempts)
        Ok(value) -> Ok(value)
        Error(error) -> Error(error)
      }
    Error(Nil) -> retry(resolve, operation, attempts)
  }
}

fn retry(
  resolve: fn() -> Result(Tables, Nil),
  operation: fn(Tables) -> Result(a, shelf.ShelfError),
  attempts: Int,
) -> Result(a, shelf.ShelfError) {
  case attempts <= 0 {
    True -> Error(shelf.TableClosed)
    False -> {
      process.sleep(retry_delay_ms)
      run_attempt(resolve, operation, attempts - 1)
    }
  }
}

/// Keep missing keys distinct from corrupt or unavailable storage.
fn optional(result: Result(a, shelf.ShelfError)) -> Result(a, store.ReadError) {
  case result {
    Ok(value) -> Ok(value)
    Error(shelf.NotFound) -> Error(store.NotFound)
    Error(_) -> Error(store.Unavailable)
  }
}

fn list_refs(
  tables: Tables,
  tenant: String,
) -> Result(List(#(String, String)), shelf.ShelfError) {
  use refs <- result.try(case bag.lookup(from: tables.refs_index, key: tenant) {
    Ok(refs) -> Ok(refs)
    Error(shelf.NotFound) -> Ok([])
    Error(error) -> Error(error)
  })
  refs
  |> list.try_map(fn(ref) {
    case set.lookup(from: tables.refs, key: #(tenant, ref)) {
      Ok(sha) -> Ok(Some(#(ref, sha)))
      Error(shelf.NotFound) -> Ok(None)
      Error(error) -> Error(error)
    }
  })
  |> result.map(fn(values) {
    list.filter_map(values, fn(value) {
      case value {
        Some(value) -> Ok(value)
        None -> Error(Nil)
      }
    })
  })
}

fn open_tables(data_directory: String) -> Result(Tables, shelf.ShelfError) {
  use refs <- result.try(open(
    data_directory,
    "floodgate_refs",
    "refs.dets",
    string_pair_key(),
    decode.string,
  ))
  case
    {
      use refs_index <- result.try(open_bag(
        data_directory,
        "floodgate_refs_index",
        "refs_index.dets",
        decode.string,
        decode.string,
      ))
      case
        {
          use tenants <- result.try(open(
            data_directory,
            "floodgate_tenants",
            "tenants.dets",
            decode.string,
            tenant_value(),
          ))
          case
            {
              use admin_users <- result.try(open(
                data_directory,
                "floodgate_admin_users",
                "admin_users.dets",
                decode.string,
                admin_user_value(),
              ))
              case
                {
                  use admin_sessions <- result.try(open(
                    data_directory,
                    "floodgate_admin_sessions",
                    "admin_sessions.dets",
                    decode.string,
                    admin_session_value(),
                  ))
                  Ok(Tables(
                    refs:,
                    refs_index:,
                    tenants:,
                    admin_users:,
                    admin_sessions:,
                  ))
                }
              {
                Ok(tables) -> Ok(tables)
                Error(error) -> {
                  let _ = set.close(admin_users)
                  Error(error)
                }
              }
            }
          {
            Ok(tables) -> Ok(tables)
            Error(error) -> {
              let _ = set.close(tenants)
              Error(error)
            }
          }
        }
      {
        Ok(tables) -> Ok(tables)
        Error(error) -> {
          let _ = bag.close(refs_index)
          Error(error)
        }
      }
    }
  {
    Ok(tables) -> Ok(tables)
    Error(error) -> {
      let _ = set.close(refs)
      Error(error)
    }
  }
}

fn open(
  data_directory: String,
  name: String,
  path: String,
  key: decode.Decoder(k),
  value: decode.Decoder(v),
) -> Result(PSet(k, v), shelf.ShelfError) {
  let config =
    shelf.config(name: name, path: path, base_directory: data_directory)
    |> shelf.write_mode(mode: shelf.WriteThrough)
  set.open_config(config: config, key: key, value: value)
}

/// Fill missing ref-index entries from the authoritative refs table.
///
/// This repairs both a missing pre-index file and a partially written index.
/// Document ops no longer need a shared index because they live in `document_store`.
fn backfill_indexes(tables: Tables) -> Result(Nil, shelf.ShelfError) {
  use refs <- result.try(set.to_list(from: tables.refs))
  use indexed <- result.try(bag.to_list(from: tables.refs_index))
  let indexed = gleam_set.from_list(indexed)
  list.try_each(refs, fn(entry) {
    let #(#(tenant, ref), _sha) = entry
    case gleam_set.contains(indexed, #(tenant, ref)) {
      True -> Ok(Nil)
      False -> bag.insert(into: tables.refs_index, key: tenant, value: ref)
    }
  })
}

fn close_tables(tables: Tables) -> Nil {
  let _ = set.close(tables.refs)
  let _ = bag.close(tables.refs_index)
  let _ = set.close(tables.tenants)
  let _ = set.close(tables.admin_users)
  let _ = set.close(tables.admin_sessions)
  Nil
}

fn open_bag(
  data_directory: String,
  name: String,
  path: String,
  key: decode.Decoder(k),
  value: decode.Decoder(v),
) -> Result(PBag(k, v), shelf.ShelfError) {
  let config =
    shelf.config(name: name, path: path, base_directory: data_directory)
    |> shelf.write_mode(mode: shelf.WriteThrough)
  bag.open_config(config: config, key: key, value: value)
}

fn string_pair_key() -> decode.Decoder(#(String, String)) {
  use a <- decode.field(0, decode.string)
  use b <- decode.field(1, decode.string)
  decode.success(#(a, b))
}

fn tenant_value() -> decode.Decoder(#(String, String, String)) {
  use name <- decode.field(0, decode.string)
  use secret1 <- decode.field(1, decode.string)
  use secret2 <- decode.field(2, decode.string)
  decode.success(#(name, secret1, secret2))
}

fn admin_user_value() -> decode.Decoder(#(String, String, String, Int)) {
  use github_username <- decode.field(0, decode.string)
  use display_name <- decode.field(1, decode.string)
  use email <- decode.field(2, decode.string)
  use created_at <- decode.field(3, decode.int)
  decode.success(#(github_username, display_name, email, created_at))
}

fn admin_session_value() -> decode.Decoder(#(String, Int, Int)) {
  use user_id <- decode.field(0, decode.string)
  use created_at <- decode.field(1, decode.int)
  use expires_at <- decode.field(2, decode.int)
  decode.success(#(user_id, created_at, expires_at))
}

@external(erlang, "floodgate_shelf_ffi", "ensure_dir")
fn ensure_directory(directory: String) -> Result(Nil, String)

@external(erlang, "floodgate_shelf_ffi", "publish_tables")
fn publish_tables(name: process.Name(Message), tables: Tables) -> Nil

@external(erlang, "floodgate_shelf_ffi", "lookup_tables")
fn lookup_tables(name: process.Name(Message)) -> Result(Tables, Nil)
