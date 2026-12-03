//// Content-addressed storage for blobs, trees, commits, and refs.
////
//// A thin adapter over the shared `silt` library (git object model + REST
//// response shapes) and floodgate's own `store.Backend`. `silt` owns the
//// hashing, serialization, and response shaping; this module wires those to
//// persistence and the tenant/store closure. See Levee ADR-006.

import floodgate/store
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import silt/object
import silt/rest

pub type PublicationError {
  StorageUnavailable
  CorruptPublication(reason: String)
}

pub type ObjectError {
  InvalidObject
  ObjectStorageUnavailable
}

/// A document's published first-parent chain, newest first, as `#(sha, body)`.
///
/// Each commit must hash to its id and name a readable root tree, so a damaged
/// chain is an error rather than a short history.
pub fn published_chain(
  storage: store.Backend,
  topic: String,
  head: String,
) -> Result(List(#(String, String)), PublicationError) {
  collect_chain(storage, topic, head, set.new(), [])
}

fn collect_chain(
  storage: store.Backend,
  topic: String,
  sha: String,
  seen: set.Set(String),
  collected: List(#(String, String)),
) -> Result(List(#(String, String)), PublicationError) {
  use Nil <- result.try(case set.contains(seen, sha) {
    True -> Error(CorruptPublication("Cycle in published commit history"))
    False -> Ok(Nil)
  })
  use body <- result.try(
    fetch_commit(storage, topic, sha)
    |> result.map_error(fn(error) {
      case error {
        store.NotFound -> CorruptPublication("Published commit is missing")
        store.Unavailable -> StorageUnavailable
      }
    }),
  )
  use Nil <- result.try(case object.object_id("commits", body) == Ok(sha) {
    True -> Ok(Nil)
    False -> Error(CorruptPublication("Published commit hash does not match"))
  })
  use commit <- result.try(
    object.decode_commit(body)
    |> result.replace_error(CorruptPublication("Published commit is invalid")),
  )
  use tree <- result.try(
    fetch(storage, topic, commit.tree)
    |> result.map_error(fn(error) {
      case error {
        store.NotFound -> CorruptPublication("Published root tree is missing")
        store.Unavailable -> StorageUnavailable
      }
    }),
  )
  use _ <- result.try(
    object.decode_tree(tree)
    |> result.replace_error(CorruptPublication("Published root tree is invalid")),
  )
  let collected = [#(sha, body), ..collected]
  case commit.parents {
    [] -> Ok(list.reverse(collected))
    [parent, ..] ->
      collect_chain(storage, topic, parent, set.insert(seen, sha), collected)
  }
}

/// Store an object's raw body, returning its content-addressed id.
///
/// Commits belong to a document. Blobs and trees are tenant-shared because
/// Routerlicious drivers cache uploaded hashes across documents.
pub fn create(
  storage: store.Backend,
  topic: String,
  kind: String,
  body: String,
) -> Result(String, ObjectError) {
  use sha <- result.try(
    object.object_id(kind, body) |> result.replace_error(InvalidObject),
  )
  let namespace = case kind {
    "commits" -> topic
    _ -> object_namespace(topic)
  }
  use Nil <- result.try(
    store.put_object(storage, namespace, sha, body)
    |> result.replace_error(ObjectStorageUnavailable),
  )
  Ok(sha)
}

/// Fetch a blob or tree's raw body by SHA within the document's tenant.
pub fn fetch(
  storage: store.Backend,
  topic: String,
  sha: String,
) -> Result(String, store.ReadError) {
  store.get_object(storage, object_namespace(topic), sha)
}

pub fn fetch_commit(
  storage: store.Backend,
  topic: String,
  sha: String,
) -> Result(String, store.ReadError) {
  store.get_object(storage, topic, sha)
}

pub fn fetch_kind(
  storage: store.Backend,
  topic: String,
  kind: String,
  sha: String,
) -> Result(String, store.ReadError) {
  case kind {
    "commits" -> fetch_commit(storage, topic, sha)
    _ -> fetch(storage, topic, sha)
  }
}

pub fn put_ref(
  storage: store.Backend,
  tenant: String,
  ref: String,
  sha: String,
) -> Result(Nil, Nil) {
  store.put_ref(storage, tenant, rest.normalize_ref(ref), sha)
}

/// `Ok(False)` when the ref already exists with a different sha; `Error(Nil)`
/// when storage itself failed.
pub fn create_ref(
  storage: store.Backend,
  tenant: String,
  ref: String,
  sha: String,
) -> Result(Bool, Nil) {
  store.create_ref(storage, tenant, rest.normalize_ref(ref), sha)
}

pub fn get_ref(
  storage: store.Backend,
  tenant: String,
  ref: String,
) -> Result(String, store.ReadError) {
  store.get_ref(storage, tenant, rest.normalize_ref(ref))
}

/// The ref name a document's latest summary is served under. It is derived
/// from the document's summary pointer on every read and never stored, so it
/// cannot disagree with the pointer (ADR-011).
pub fn summary_ref(document_id: String) -> String {
  "refs/heads/" <> document_id
}

pub fn head_document(ref: String) -> Option(String) {
  let normalized = rest.normalize_ref(ref)
  case string.starts_with(normalized, "refs/heads/") {
    True -> Some(string.drop_start(normalized, 11))
    False -> None
  }
}

pub fn list_refs(
  storage: store.Backend,
  tenant: String,
) -> Result(List(#(String, String)), Nil) {
  store.list_refs(storage, tenant)
}

pub fn decode_ref(body: String) -> Result(#(String, String), Nil) {
  object.decode_ref(body)
}

pub fn object_response(
  storage: store.Backend,
  base_url: String,
  tenant: String,
  topic: String,
  kind: String,
  sha: String,
  body: String,
  recursive: Bool,
) -> Result(json.Json, ObjectError) {
  // Silt walks child trees through this fetch. It reports a missing child as
  // `InvalidObject` and an outage as `StoreUnavailable`, never a partial tree.
  rest.object_response(base_url, tenant, kind, sha, body, recursive, fn(sha) {
    fetch(storage, topic, sha)
    |> result.map_error(fn(error) {
      case error {
        store.NotFound -> rest.Missing
        store.Unavailable -> rest.Unavailable
      }
    })
  })
  |> result.map_error(fn(error) {
    case error {
      rest.InvalidObject -> InvalidObject
      rest.StoreUnavailable -> ObjectStorageUnavailable
    }
  })
}

pub fn commit_details_response(
  base_url: String,
  tenant: String,
  sha: String,
  body: String,
) -> Result(json.Json, Nil) {
  rest.commit_details_response(base_url, tenant, sha, body)
}

pub fn commit_history_response(
  storage: store.Backend,
  base_url: String,
  tenant: String,
  topic: String,
  sha: String,
  count: Int,
) -> Result(List(json.Json), PublicationError) {
  case count > 0 {
    False -> Ok([])
    True -> {
      use body <- result.try(
        fetch_commit(storage, topic, sha)
        |> result.map_error(fn(error) {
          case error {
            store.NotFound -> CorruptPublication("Commit is missing")
            store.Unavailable -> StorageUnavailable
          }
        }),
      )
      use commit <- result.try(
        object.decode_commit(body)
        |> result.replace_error(CorruptPublication("Commit is invalid")),
      )
      use response <- result.try(
        rest.commit_details_response(base_url, tenant, sha, body)
        |> result.replace_error(CorruptPublication("Commit is invalid")),
      )
      use parents <- result.try(case commit.parents {
        [] -> Ok([])
        [parent, ..] ->
          commit_history_response(
            storage,
            base_url,
            tenant,
            topic,
            parent,
            count - 1,
          )
      })
      Ok([response, ..parents])
    }
  }
}

/// `None` means the requested SHA is not a published version of this document.
pub fn published_history_response(
  storage: store.Backend,
  base_url: String,
  tenant: String,
  topic: String,
  head: String,
  requested: Option(String),
  count: Int,
) -> Result(Option(List(json.Json)), PublicationError) {
  use chain <- result.try(published_chain(storage, topic, head))
  let chain = case requested {
    None -> chain
    Some(sha) -> list.drop_while(chain, fn(entry) { entry.0 != sha })
  }
  case chain {
    [] -> Ok(None)
    _ -> {
      use responses <- result.try(
        list.try_map(list.take(chain, count), fn(entry) {
          rest.commit_details_response(base_url, tenant, entry.0, entry.1)
          |> result.replace_error(CorruptPublication(
            "Published commit is invalid",
          ))
        }),
      )
      Ok(Some(responses))
    }
  }
}

pub fn ref_response(
  base_url: String,
  tenant: String,
  ref: String,
  sha: String,
) -> json.Json {
  rest.ref_response(base_url, tenant, ref, sha)
}

fn object_namespace(topic: String) -> String {
  case string.split(topic, ":") {
    ["document", tenant, ..] -> tenant
    _ -> topic
  }
}
