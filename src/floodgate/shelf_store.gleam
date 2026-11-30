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
//// Shelf creates `protected` ETS tables (owner-only writes), but Floodgate
//// writes from session actors and REST handler processes, so each table is
//// swapped to `public` after opening — see `floodgate_shelf_ffi:make_table_public`,
//// the analogue of levee's `storage_ffi_helpers:make_table_public`.
////
//// Only data that is *not* document-scoped lives in the shared tables below.
//// A document's own marker, ops, summary pointer, and git objects live in one
//// DETS file per document — see `floodgate/document_store` for why, and for the
//// ownership and lifetime rules that come with it.

import floodgate/admin_auth.{AdminSession, AdminUser}
import floodgate/document_store.{type DocumentStore}
import floodgate/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import shelf
import shelf/bag.{type PBag}
import shelf/set.{type PSet}

const retry_attempts = 500

const retry_delay_ms = 10

type Tables {
  Tables(
    /// `#(topic, sha) → body`, the pre-per-document objects table. Retained
    /// read-only as a fallback so blobs written before the split stay
    /// readable; nothing writes to it any more. See `new`.
    objects: PSet(#(String, String), String),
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
  |> actor.on_message(fn(tables, message) {
    case message {
      Ping(reply) -> {
        process.send(reply, Nil)
        actor.continue(tables)
      }
    }
  })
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
  Ok(
    backend(fn() { lookup_tables(name) }, document_store, fn(builder) {
      builder
    }),
  )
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
  backend(fn() { lookup_tables(name) }, document_store, fn(builder) {
    builder
    |> static_supervisor.add(child_spec(name, data_directory))
    |> document_store.supervise(document_store)
  })
}

/// Build the storage boundary over shared tables and the document store.
fn backend(
  resolve: fn() -> Result(Tables, Nil),
  document_store: DocumentStore,
  supervise: fn(static_supervisor.Builder) -> static_supervisor.Builder,
) -> store.Backend {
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
    // Legacy objects remain readable from the old shared table.
    get_object: fn(topic, sha) {
      case document_store.get_object(document_store, topic, sha) {
        Ok(data) -> Ok(data)
        Error(store.Unavailable) -> Error(store.Unavailable)
        Error(store.NotFound) ->
          optional(
            run(resolve, fn(tables) {
              set.lookup(from: tables.objects, key: #(topic, sha))
            }),
          )
      }
    },
    put_ref: fn(tenant, ref, sha) {
      run(resolve, fn(tables) {
        use _ <- result.try(set.insert(
          into: tables.refs,
          key: #(tenant, ref),
          value: sha,
        ))
        bag.insert(into: tables.refs_index, key: tenant, value: ref)
      })
      |> result.replace_error(Nil)
    },
    create_ref: fn(tenant, ref, sha) {
      create_ref(resolve, tenant, ref, sha, False, retry_attempts)
    },
    delete_ref: fn(tenant, ref) {
      run(resolve, fn(tables) {
        use _ <- result.try(
          set.delete_key(from: tables.refs, key: #(tenant, ref)),
        )
        bag.delete_object(from: tables.refs_index, key: tenant, value: ref)
      })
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
    create_tenant: fn(name) {
      let id = store.generate_tenant_id()
      let secret1 = store.generate_tenant_secret()
      let secret2 = store.generate_tenant_secret()
      use Nil <- result.try(
        run(resolve, fn(tables) {
          set.insert(into: tables.tenants, key: id, value: #(
            name,
            secret1,
            secret2,
          ))
        })
        |> result.replace_error(Nil),
      )
      Ok(store.TenantWithSecrets(id:, name:, secret1:, secret2:))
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
      run(resolve, fn(tables) {
        use data <- result.try(set.lookup(from: tables.tenants, key: id))
        let #(name, secret1, secret2) = data
        let updated = case slot {
          store.Slot1 -> #(name, new_secret, secret2)
          store.Slot2 -> #(name, secret1, new_secret)
        }
        set.insert(into: tables.tenants, key: id, value: updated)
        |> result.map(fn(_) { new_secret })
      })
      |> optional
    },
    register_tenant: fn(id, secret) {
      use Nil <- result.try(
        run(resolve, fn(tables) {
          set.insert(into: tables.tenants, key: id, value: #(
            id,
            secret,
            store.generate_tenant_secret(),
          ))
        })
        |> result.replace_error(Nil),
      )
      Ok(Nil)
    },
    unregister_tenant: fn(id) {
      use Nil <- result.try(
        run(resolve, fn(tables) {
          set.delete_key(from: tables.tenants, key: id)
        })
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
        run(resolve, fn(tables) {
          set.insert(into: tables.admin_users, key: user.id, value: #(
            user.github_username,
            user.display_name,
            user.email,
            user.created_at,
          ))
        })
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
        run(resolve, fn(tables) {
          set.insert(into: tables.admin_sessions, key: session.id, value: #(
            session.user_id,
            session.created_at,
            session.expires_at,
          ))
        })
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
        run(resolve, fn(tables) {
          set.delete_key(from: tables.admin_sessions, key: id)
        })
        |> result.replace_error(Nil),
      )
      Ok(Nil)
    },
  )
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

fn create_ref(
  resolve: fn() -> Result(Tables, Nil),
  tenant: String,
  ref: String,
  sha: String,
  created: Bool,
  attempts: Int,
) -> Result(Bool, Nil) {
  case resolve() {
    Error(Nil) -> retry_create_ref(resolve, tenant, ref, sha, created, attempts)
    Ok(tables) ->
      case set.insert_new(into: tables.refs, key: #(tenant, ref), value: sha) {
        Ok(Nil) ->
          index_created_ref(resolve, tables, tenant, ref, sha, True, attempts)
        Error(shelf.KeyAlreadyPresent) if created ->
          case set.lookup(from: tables.refs, key: #(tenant, ref)) {
            Ok(existing) if existing == sha ->
              index_created_ref(
                resolve,
                tables,
                tenant,
                ref,
                sha,
                True,
                attempts,
              )
            Ok(_) -> Ok(False)
            Error(shelf.TableClosed) ->
              retry_create_ref(resolve, tenant, ref, sha, True, attempts)
            Error(_) -> Error(Nil)
          }
        Error(shelf.KeyAlreadyPresent) -> Ok(False)
        Error(shelf.TableClosed) ->
          retry_create_ref(resolve, tenant, ref, sha, True, attempts)
        Error(_) -> Error(Nil)
      }
  }
}

fn index_created_ref(
  resolve: fn() -> Result(Tables, Nil),
  tables: Tables,
  tenant: String,
  ref: String,
  sha: String,
  created: Bool,
  attempts: Int,
) -> Result(Bool, Nil) {
  case bag.insert(into: tables.refs_index, key: tenant, value: ref) {
    Ok(Nil) -> Ok(created)
    Error(shelf.TableClosed) ->
      retry_create_ref(resolve, tenant, ref, sha, created, attempts)
    Error(_) -> Error(Nil)
  }
}

fn retry_create_ref(
  resolve: fn() -> Result(Tables, Nil),
  tenant: String,
  ref: String,
  sha: String,
  created: Bool,
  attempts: Int,
) -> Result(Bool, Nil) {
  case attempts <= 0 {
    True -> Error(Nil)
    False -> {
      process.sleep(retry_delay_ms)
      create_ref(resolve, tenant, ref, sha, created, attempts - 1)
    }
  }
}

fn open_tables(data_directory: String) -> Result(Tables, shelf.ShelfError) {
  use objects <- result.try(open(
    data_directory,
    "floodgate_objects",
    "objects.dets",
    string_pair_key(),
    decode.string,
  ))
  case
    {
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
                        objects:,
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
  {
    Ok(tables) -> Ok(tables)
    Error(error) -> {
      let _ = set.close(objects)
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
  |> result.map(make_table_public)
}

/// Fill missing ref-index entries from the authoritative refs table.
///
/// This repairs both a missing pre-index file and a partially written index.
/// Document ops no longer need a shared index because they live in `document_store`.
fn backfill_indexes(tables: Tables) -> Result(Nil, shelf.ShelfError) {
  use ref_count <- result.try(set.size(of: tables.refs))
  use ref_index_count <- result.try(bag.size(of: tables.refs_index))
  case ref_index_count < ref_count {
    True -> {
      use refs <- result.try(set.to_list(from: tables.refs))
      list.try_each(refs, fn(entry) {
        let #(#(tenant, ref), _sha) = entry
        bag.insert(into: tables.refs_index, key: tenant, value: ref)
      })
    }
    False -> Ok(Nil)
  }
}

fn close_tables(tables: Tables) -> Nil {
  let _ = set.close(tables.objects)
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
  |> result.map(make_bag_public)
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

@external(erlang, "floodgate_shelf_ffi", "make_table_public")
fn make_table_public(table: PSet(k, v)) -> PSet(k, v)

/// The same FFI: it reads the table type back from `ets:info`, and `PBag` has
/// the identical record layout to `PSet`, so a bag stays a bag.
@external(erlang, "floodgate_shelf_ffi", "make_table_public")
fn make_bag_public(table: PBag(k, v)) -> PBag(k, v)

@external(erlang, "floodgate_shelf_ffi", "publish_tables")
fn publish_tables(name: process.Name(Message), tables: Tables) -> Nil

@external(erlang, "floodgate_shelf_ffi", "lookup_tables")
fn lookup_tables(name: process.Name(Message)) -> Result(Tables, Nil)
