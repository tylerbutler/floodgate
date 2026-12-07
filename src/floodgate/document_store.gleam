//// One DETS file per document.
////
//// `floodgate/shelf_store` used to keep every document's data in a handful of
//// server-wide tables — one `ops.dets` for the whole node, one `objects.dets`,
//// and so on. A document was a *row*. That had three costs: shelf mirrors each
//// table into ETS at open, so memory grew with all data ever written rather
//// than with active documents; a document could not be copied, archived, or
//// deleted on its own; and DETS' 2 GB per-file ceiling was shared by every
//// document on the server.
////
//// Here a document is a file. Everything document-scoped lives in one shelf
//// table per document — the marker, ops, the summary pointer, and git objects —
//// keyed by a tag so it is one file, one DETS handle, one ETS mirror. Data that
//// is *not* document-scoped (refs, tenants, admin users and sessions) stays in
//// `shelf_store`'s shared tables.
////
//// Each table is ETS in front of DETS in `WriteThrough` mode. Reads use ETS
//// directly; the owner serializes writes with the table's open/close lifecycle.
////
//// ## Ownership
////
//// A shelf table's ETS mirror belongs to the process that opened it, so a table
//// opened by a REST handler would die with the request. Opens therefore go
//// through one supervised owner actor, which also serializes them — two
//// processes opening the same path concurrently would otherwise build two ETS
//// mirrors over one DETS file and diverge.
////
//// Read resolution does *not* go through that actor. Open tables are published in a
//// public ETS table (`floodgate/document_registry`, the same mechanism and the same
//// reasoning as topic → document-actor lookup) so a hit is resolved in the
//// calling process and costs no message hop. Only a miss pays the call.
////
//// If the owner dies, its ETS mirrors die with it and `document_registry`'s table —
//// owned by the same process — goes too, so the restarted owner starts from an
//// empty cache and reopens from DETS. `WriteThrough` means nothing is lost.
////
//// ## Eviction
////
//// A table left open holds its document's whole contents in ETS, so a server
//// that had seen a million documents would hold a million documents' data —
//// the very thing the split is meant to fix. The owner therefore sweeps on the
//// same cadence and the same `FLOODGATE_DOC_IDLE_MS` window the document
//// actors use, closing tables untouched for a full window, and evicts the
//// least recently used when `FLOODGATE_MAX_OPEN_DOCUMENTS` open files would be
//// exceeded.
////
//// Mutations and closes run in the owner, with protected ETS mirrors. Shelf
//// rewrites DETS from ETS during close even in `WriteThrough` mode; serializing
//// those operations prevents a close snapshot from losing an acknowledged write.
//// Eviction is deliberately *not* tied to a document actor stopping. Read-only
//// REST paths open tables for documents that never get an actor, and one timer
//// covers both.
////
//// Reads remain outside the owner. A caller resolves a handle from ETS and may
//// be evicted before it uses it; shelf
//// wraps every ETS call and returns `TableClosed` rather than crashing, so
//// `with_table` conditionally drops the stale row, reopens, and retries once.
////
//// ## File layout
////
//// `{data_dir}/documents/t{hex tenant}/d{hex document id}.dets`
////
//// Document ids are client-supplied and unbounded, so both components are
//// hex-encoded: reversible (`xxd -r -p` names the document), fixed alphabet,
//// filesystem-safe, no traversal, no case-folding surprise, and one code path
//// rather than a sanitise-or-hash conditional. The `t`/`d` prefixes keep an
//// empty tenant or document id from producing an empty or dotfile name.

import floodgate/document_registry.{type Registry}
import floodgate/safe_call
import floodgate/store
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import shelf
import shelf/set.{type PSet}

/// A document's table. One key space, tagged by `key_*` below, so a document is
/// a single file rather than four.
pub type Table =
  PSet(#(String, String), String)

/// Key tags. The second key element is the tag's parameter — a sequence number
/// for an op, a sha for an object, empty where the tag is the whole key.
const key_marker = "d"

const key_op = "o"

const key_summary = "s"

const key_object = "b"

pub type Message {
  /// Open (or return the already-open) table for a document. `create` is False
  /// for reads: opening a shelf table creates its DETS file, so a read of a
  /// document that does not exist would otherwise bring it into existence —
  /// which both breaks `exists` and lets an unauthenticated probe litter the
  /// data directory.
  Open(
    topic: String,
    create: Bool,
    reply: Subject(Result(Table, shelf.ShelfError)),
  )
  Put(
    topic: String,
    key: #(String, String),
    value: String,
    reply: Subject(Result(Nil, shelf.ShelfError)),
  )
  /// Close tables untouched for a full idle window.
  Sweep
}

pub opaque type DocumentStore {
  DocumentStore(
    name: process.Name(Message),
    registry: Registry(Entry),
    data_directory: String,
  )
}

/// What the lookup table holds: the open table and when it was last used.
///
/// The timestamp rides in the same row as the handle so touching a document
/// costs the one ETS write the lookup already knows how to do, rather than a
/// second table or a message to the owner on every read.
pub type Entry =
  #(Table, Int)

/// Tables open at once, capped so a burst of document opens cannot exhaust file
/// descriptors before the idle sweep gets to them — each open document costs a
/// DETS handle, a guardian process, and an ETS table. `0` disables the cap.
fn max_open_documents() -> Int {
  case int.parse(getenv("FLOODGATE_MAX_OPEN_DOCUMENTS", "")) {
    Ok(value) if value >= 0 -> value
    Ok(_) | Error(_) -> 1024
  }
}

/// The window an open table survives without being touched. Shared with the
/// document actors' own idle timer (`session.idle_document_ms`) deliberately:
/// they describe the same "nobody is using this document" condition at two
/// layers, and two knobs that must agree is one knob.
fn idle_document_ms() -> Int {
  case int.parse(getenv("FLOODGATE_DOC_IDLE_MS", "")) {
    Ok(value) if value >= 0 -> value
    Ok(_) | Error(_) -> 300_000
  }
}

/// Allocate a document store rooted at `data_dir`. The owner actor is *not*
/// started here — `supervise` adds it to the runtime's supervision tree, and
/// every accessor resolves the name at call time, so a restart is invisible to
/// holders of this value.
pub fn new(data_directory: String) -> DocumentStore {
  let name = process.new_name("floodgate_doc_store")
  DocumentStore(
    name:,
    registry: document_registry.from_name(name),
    data_directory:,
  )
}

pub fn supervise(
  builder: static_supervisor.Builder,
  document_store: DocumentStore,
) -> static_supervisor.Builder {
  static_supervisor.add(builder, child_spec(document_store))
}

/// A document store with its owner started eagerly and unsupervised, for tests
/// and embedding. A runtime should use `new` + `supervise` instead, the same
/// split `memory_store.new`/`memory_store.supervised` makes and for the same
/// reason: an unsupervised owner that dies leaves every open call timing out.
pub fn started(
  data_directory: String,
) -> Result(DocumentStore, actor.StartError) {
  let document_store = new(data_directory)
  start(document_store) |> result.map(fn(_) { document_store })
}

fn child_spec(
  document_store: DocumentStore,
) -> supervision.ChildSpecification(Subject(Message)) {
  supervision.worker(fn() { start(document_store) })
}

/// Everything the owner knows: the store, the tables it has opened, and the
/// windows it enforces.
///
/// `open` duplicates what the lookup table holds so the sweep can enumerate
/// tables without a `to_list` over a table other processes are writing to. The
/// authoritative *timestamps* still live in the lookup table, because callers
/// are what update them.
type OwnerState {
  OwnerState(
    document_store: DocumentStore,
    open: Dict(String, Table),
    idle_ms: Int,
    max_open: Int,
  )
}

fn start(
  document_store: DocumentStore,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  // Read once, at start: the sweep cadence and the window it enforces must
  // agree, and re-reading per sweep would let them disagree.
  let idle_ms = idle_document_ms()
  actor.new_with_initialiser(1000, fn(self) {
    // Both the cache table and every table it will hold belong to this process,
    // so they share its lifetime — see the module doc.
    document_registry.open(document_store.registry)
    use Nil <- result.try(ensure_directory(document_store.data_directory))
    schedule_sweep(self, idle_ms)
    actor.initialised(OwnerState(
      document_store:,
      open: dict.new(),
      idle_ms:,
      max_open: max_open_documents(),
    ))
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle)
  |> actor.named(document_store.name)
  |> actor.start
}

/// Sweeps run at half the idle window, so a table is closed between one and two
/// windows after its last use — the same relationship `session.schedule_sweep`
/// uses, and the same one beryl uses between its heartbeat timeout and check
/// interval.
fn schedule_sweep(self: Subject(Message), idle_ms: Int) -> Nil {
  case idle_ms {
    0 -> Nil
    _ -> {
      let _ = process.send_after(self, int.max(idle_ms / 2, 1), Sweep)
      Nil
    }
  }
}

fn handle(
  state: OwnerState,
  message: Message,
) -> actor.Next(OwnerState, Message) {
  case message {
    Open(topic, create, reply) -> {
      let #(state, table) = acquire(state, topic, create)
      process.send(reply, table)
      actor.continue(state)
    }
    Put(topic, key, value, reply) -> {
      let #(state, table) = acquire(state, topic, True)
      process.send(reply, {
        use table <- result.try(table)
        set.insert(into: table, key:, value:)
      })
      actor.continue(state)
    }
    Sweep -> {
      let cutoff = now_ms() - state.idle_ms
      let state =
        close_all(
          state,
          dict.keys(
            dict.filter(state.open, fn(topic, _table) {
              case last_used(state, topic) {
                None -> True
                Some(timestamp) -> timestamp <= cutoff
              }
            }),
          ),
        )
      schedule_sweep(
        process.named_subject(state.document_store.name),
        state.idle_ms,
      )
      actor.continue(state)
    }
  }
}

/// The owner's map is authoritative even when a reader removed a stale row.
fn acquire(
  state: OwnerState,
  topic: String,
  create: Bool,
) -> #(OwnerState, Result(Table, shelf.ShelfError)) {
  case dict.get(state.open, topic) {
    Ok(table) -> {
      document_registry.insert(state.document_store.registry, topic, #(
        table,
        now_ms(),
      ))
      #(state, Ok(table))
    }
    Error(Nil) -> {
      case
        check_document_file(state.document_store.data_directory, topic, create)
      {
        Error(error) -> #(state, Error(error))
        Ok(Nil) -> {
          let #(state, room) = enforce_max_open(state)
          let opened = {
            use Nil <- result.try(room)
            open_table(state.document_store.data_directory, topic)
          }
          case opened {
            Error(error) -> #(state, Error(error))
            Ok(table) -> {
              document_registry.insert(state.document_store.registry, topic, #(
                table,
                now_ms(),
              ))
              #(
                OwnerState(..state, open: dict.insert(state.open, topic, table)),
                Ok(table),
              )
            }
          }
        }
      }
    }
  }
}

/// Make room for one more open table, closing the least recently used when the
/// cap is already reached. Reuses the sweep's own close path, so there is one
/// place a table stops being open.
fn enforce_max_open(
  state: OwnerState,
) -> #(OwnerState, Result(Nil, shelf.ShelfError)) {
  case state.max_open {
    0 -> #(state, Ok(Nil))
    max ->
      case dict.size(state.open) < max {
        True -> #(state, Ok(Nil))
        False ->
          case
            dict.keys(state.open)
            |> list.sort(fn(left, right) {
              case last_used(state, left), last_used(state, right) {
                None, None -> order.Eq
                None, Some(_) -> order.Lt
                Some(_), None -> order.Gt
                Some(left), Some(right) -> int.compare(left, right)
              }
            })
          {
            [] -> #(state, Ok(Nil))
            [oldest, ..] -> close_one(state, oldest)
          }
      }
  }
}

/// A missing row is older than any timestamp, including negative monotonic time.
fn last_used(state: OwnerState, topic: String) -> Option(Int) {
  case document_registry.lookup(state.document_store.registry, topic) {
    Ok(#(_table, last_used)) -> Some(last_used)
    Error(Nil) -> None
  }
}

/// Failed closes retain live tables for a later sweep or cap eviction to retry.
fn close_all(state: OwnerState, topics: List(String)) -> OwnerState {
  list.fold(topics, state, fn(state, topic) {
    let #(state, _) = close_one(state, topic)
    state
  })
}

fn close_one(
  state: OwnerState,
  topic: String,
) -> #(OwnerState, Result(Nil, shelf.ShelfError)) {
  case dict.get(state.open, topic) {
    Error(Nil) -> #(state, Ok(Nil))
    Ok(table) -> {
      let outcome = set.close(table)
      case outcome {
        Error(shelf.TableClosed) | Ok(Nil) -> Nil
        Error(error) -> log_close_failure(topic, error)
      }
      let #(closed, outcome) = close_status(table, outcome)
      let state = case closed {
        True -> {
          // Only this owner can publish a replacement.
          document_registry.delete(state.document_store.registry, topic)
          OwnerState(..state, open: dict.delete(state.open, topic))
        }
        False -> state
      }
      #(state, outcome)
    }
  }
}

/// Shelf may tear down ETS before returning a final DETS close error.
@internal
pub fn close_status(
  table: Table,
  outcome: Result(Nil, shelf.ShelfError),
) -> #(Bool, Result(Nil, shelf.ShelfError)) {
  case outcome {
    Ok(Nil) | Error(shelf.TableClosed) -> #(True, Ok(Nil))
    Error(_) -> #(set.size(table) == Error(shelf.TableClosed), outcome)
  }
}

/// Resolve a document's table, opening it if this is its first touch, and mark
/// it used so the sweep leaves it alone.
///
/// A hit is answered from public ETS in the calling process. Only a miss calls
/// the owner, and the timeout is generous because opening streams the whole
/// DETS file through shelf's decoder into ETS — a document with a large summary
/// blob pays that once, on a cold open.
///
/// `create` is False for reads; see `Open`.
fn open(
  document_store: DocumentStore,
  topic: String,
  create: Bool,
) -> Result(Table, shelf.ShelfError) {
  case document_registry.lookup(document_store.registry, topic) {
    Ok(#(table, _last_used)) -> {
      document_registry.touch(document_store.registry, topic, table, now_ms())
      Ok(table)
    }
    Error(Nil) ->
      safe_call.call(process.named_subject(document_store.name), 10_000, Open(
        topic,
        create,
        _,
      ))
      |> result.replace_error(shelf.ErlangError("Document store call failed"))
      |> result.flatten
  }
}

/// Run a read against a document's table, reopening once if the sweep
/// closed it in between.
///
/// Losing that race is not an error: `WriteThrough` already put everything on
/// disk, so reopening produces the same table with the same contents. shelf
/// reports a closed table as `TableClosed` rather than crashing the caller,
/// which is what makes retrying possible instead of guarding with a lock.
fn with_table(
  document_store: DocumentStore,
  topic: String,
  create: Bool,
  operation: fn(Table) -> Result(a, shelf.ShelfError),
) -> Result(a, shelf.ShelfError) {
  read_attempt(document_store, topic, create, operation, True)
}

fn read_attempt(
  document_store: DocumentStore,
  topic: String,
  create: Bool,
  operation: fn(Table) -> Result(a, shelf.ShelfError),
  retry: Bool,
) -> Result(a, shelf.ShelfError) {
  case open(document_store, topic, create) {
    Ok(table) ->
      case operation(table) {
        Error(shelf.TableClosed) if retry -> {
          case document_registry.lookup(document_store.registry, topic) {
            Ok(entry) if entry.0 == table ->
              document_registry.delete_if(document_store.registry, topic, entry)
            Ok(_) | Error(Nil) -> Nil
          }
          read_attempt(document_store, topic, create, operation, False)
        }
        result -> result
      }
    Error(error) -> Error(error)
  }
}

fn check_document_file(
  data_directory: String,
  topic: String,
  create: Bool,
) -> Result(Nil, shelf.ShelfError) {
  let #(directory, file) = document_path(topic)
  case create {
    True -> Ok(Nil)
    False -> {
      use exists <- result.try(
        file_exists(data_directory <> "/" <> directory <> "/" <> file)
        |> result.replace_error(shelf.FileError("Cannot inspect document file")),
      )
      case exists {
        True -> Ok(Nil)
        False -> Error(shelf.NotFound)
      }
    }
  }
}

fn open_table(
  data_directory: String,
  topic: String,
) -> Result(Table, shelf.ShelfError) {
  let #(directory, file) = document_path(topic)
  use Nil <- result.try(
    ensure_directory(data_directory <> "/" <> directory)
    |> result.map_error(shelf.FileError),
  )
  let config =
    shelf.config(
      name: "floodgate_document",
      path: directory <> "/" <> file,
      base_directory: data_directory,
    )
    |> shelf.write_mode(mode: shelf.WriteThrough)
  // Deliberately not `let assert`: the topic is derived from a client-supplied
  // document id, and a failure to open one document must not take the node
  // down. Hex encoding already makes the path unable to escape `data_dir`, so
  // reaching here means a disk-level problem worth logging.
  case set.open_config(config: config, key: entry_key(), value: decode.string) {
    Ok(table) -> Ok(table)
    Error(error) -> {
      log_open_failure(topic, directory <> "/" <> file)
      Error(error)
    }
  }
}

/// `{documents/t<hex tenant>, d<hex document id>.dets}` for a topic.
///
/// The document id is everything after the second `:`, rejoined, so an id that
/// itself contains a colon still maps to one file rather than being truncated.
/// A topic that is not document-shaped at all lands under `t_` keyed by the
/// whole topic, so it is still stored rather than silently dropped.
fn document_path(topic: String) -> #(String, String) {
  let #(tenant, document_id) = case string.split(topic, ":") {
    ["document", tenant, ..rest] -> #(tenant, string.join(rest, ":"))
    _ -> #("", topic)
  }
  #("documents/t" <> hex(tenant), "d" <> hex(document_id) <> ".dets")
}

fn hex(value: String) -> String {
  bit_array.from_string(value) |> bit_array.base16_encode
}

/// Whether any data file exists, without opening it. A file containing only
/// staged commits does not imply that the document has been created.
pub fn exists(
  document_store: DocumentStore,
  topic: String,
) -> Result(Bool, Nil) {
  case document_registry.lookup(document_store.registry, topic) {
    Ok(_) -> Ok(True)
    Error(Nil) -> {
      let #(directory, file) = document_path(topic)
      file_exists(
        document_store.data_directory <> "/" <> directory <> "/" <> file,
      )
    }
  }
}

/// How many document tables are open right now. Read straight from the lookup
/// table, so it costs no process call. Exists so eviction is observable — a
/// test that only reads data back cannot tell a table that was closed and
/// reopened from one that was never closed.
pub fn open_count(document_store: DocumentStore) -> Int {
  document_registry.size(document_store.registry)
}

pub fn put_marker(
  document_store: DocumentStore,
  topic: String,
) -> Result(Nil, Nil) {
  put(document_store, topic, #(key_marker, ""), topic)
}

pub fn has_marker(
  document_store: DocumentStore,
  topic: String,
) -> Result(Bool, Nil) {
  case get(document_store, topic, #(key_marker, "")) {
    Ok(_) -> Ok(True)
    Error(store.NotFound) -> Ok(False)
    Error(store.Unavailable) -> Error(Nil)
  }
}

pub fn put_op(
  document_store: DocumentStore,
  topic: String,
  sequence_number: Int,
  contents: String,
) -> Result(Nil, Nil) {
  put(
    document_store,
    topic,
    #(key_op, int.to_string(sequence_number)),
    contents,
  )
}

/// Every op for a document, unordered — `store.get_ops` sorts.
///
/// Folds the document's own table and keeps the `key_op` rows. The fold visits
/// the document's objects too, but only their keys: a value is copied out only
/// for the entries this keeps, so a large summary blob is not materialised
/// here.
pub fn get_ops(
  document_store: DocumentStore,
  topic: String,
) -> Result(List(#(Int, String)), Nil) {
  with_table(document_store, topic, False, fn(table) {
    use entries <- result.try(set.to_list(from: table))
    list.try_fold(entries, [], fn(ops, entry) {
      let #(#(tag, parameter), contents) = entry
      case tag == key_op {
        False -> Ok(ops)
        True ->
          int.parse(parameter)
          |> result.map(fn(sequence_number) {
            [#(sequence_number, contents), ..ops]
          })
          |> result.replace_error(shelf.ErlangError(
            "Stored operation has an invalid sequence number",
          ))
      }
    })
  })
  |> fn(value) {
    case value {
      Ok(ops) -> Ok(ops)
      Error(shelf.NotFound) -> Ok([])
      Error(_) -> Error(Nil)
    }
  }
}

pub fn put_summary(
  document_store: DocumentStore,
  topic: String,
  handle: String,
  sequence_number: Int,
) -> Result(Nil, Nil) {
  put(
    document_store,
    topic,
    #(key_summary, ""),
    int.to_string(sequence_number) <> ":" <> handle,
  )
}

/// `NotFound` means the document has never been summarized. A malformed
/// stored pointer is unavailable storage, not an absent summary.
pub fn get_summary(
  document_store: DocumentStore,
  topic: String,
) -> Result(#(String, Int), store.ReadError) {
  use stored <- result.try(get(document_store, topic, #(key_summary, "")))
  use #(sequence_number, handle) <- result.try(
    string.split_once(stored, ":") |> result.replace_error(store.Unavailable),
  )
  int.parse(sequence_number)
  |> result.map(fn(sequence_number) { #(handle, sequence_number) })
  |> result.replace_error(store.Unavailable)
}

pub fn put_object(
  document_store: DocumentStore,
  topic: String,
  sha: String,
  body: String,
) -> Result(Nil, Nil) {
  put(document_store, topic, #(key_object, sha), body)
}

pub fn get_object(
  document_store: DocumentStore,
  topic: String,
  sha: String,
) -> Result(String, store.ReadError) {
  get(document_store, topic, #(key_object, sha))
}

fn put(
  document_store: DocumentStore,
  topic: String,
  key: #(String, String),
  value: String,
) -> Result(Nil, Nil) {
  // A dispatched mutation is never replayed, including after a timeout.
  safe_call.call(process.named_subject(document_store.name), 10_000, Put(
    topic,
    key,
    value,
    _,
  ))
  |> result.replace_error(shelf.ErlangError("Document store call failed"))
  |> result.flatten
  |> result.replace_error(Nil)
}

fn get(
  document_store: DocumentStore,
  topic: String,
  key: #(String, String),
) -> Result(String, store.ReadError) {
  with_table(document_store, topic, False, fn(table) {
    set.lookup(from: table, key: key)
  })
  |> result.map_error(fn(error) {
    case error {
      shelf.NotFound -> store.NotFound
      shelf.KeyAlreadyPresent
      | shelf.TableClosed
      | shelf.NotOwner
      | shelf.FileError(_)
      | shelf.NameConflict
      | shelf.InvalidPath(_)
      | shelf.FileSizeLimitExceeded
      | shelf.TypeMismatch(_)
      | shelf.ErlangError(_) -> store.Unavailable
    }
  })
}

fn entry_key() -> decode.Decoder(#(String, String)) {
  use tag <- decode.field(0, decode.string)
  use parameter <- decode.field(1, decode.string)
  decode.success(#(tag, parameter))
}

@external(erlang, "floodgate_ffi", "getenv")
fn getenv(name: String, default: String) -> String

/// The same monotonic clock the document actors' idle timer uses, so the two
/// idle windows measure the same thing.
@external(erlang, "floodgate_ffi", "now_ms")
fn now_ms() -> Int

@external(erlang, "floodgate_shelf_ffi", "ensure_dir")
fn ensure_directory(directory: String) -> Result(Nil, String)

@external(erlang, "floodgate_shelf_ffi", "file_exists")
fn file_exists(path: String) -> Result(Bool, Nil)

@external(erlang, "floodgate_shelf_ffi", "log_open_failure")
fn log_open_failure(topic: String, path: String) -> Nil

@external(erlang, "floodgate_shelf_ffi", "log_close_failure")
fn log_close_failure(topic: String, error: shelf.ShelfError) -> Nil
