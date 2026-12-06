import floodgate/git
import floodgate/initial_summary
import floodgate/memory_store
import floodgate/store
import gleam/dynamic
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit/should
import silt/object

@external(erlang, "initial_summary_test_ffi", "malformed_values")
fn malformed_values() -> List(dynamic.Dynamic)

@external(erlang, "initial_summary_test_ffi", "legacy_json_encoding")
fn legacy_json_encoding(body: String) -> String

pub fn persists_whole_summary_as_historian_graph_test() -> Nil {
  let storage = {
    memory_store.new() |> should.be_ok
  }
  { store.open(storage) |> should.be_ok }
  let tenant = "initial-summary-tenant"
  let document_id = "initial-summary-doc"
  let body =
    json.object([
      #(
        "summary",
        json.object([
          #("type", json.string("tree")),
          #(
            "entries",
            json.preprocessed_array([
              json.object([
                #("path", json.string("root")),
                #("type", json.string("tree")),
                #(
                  "value",
                  json.object([
                    #("type", json.string("tree")),
                    #(
                      "entries",
                      json.preprocessed_array([
                        json.object([
                          #("path", json.string("value")),
                          #("type", json.string("blob")),
                          #(
                            "value",
                            json.object([
                              #("type", json.string("blob")),
                              #("content", json.string("hello")),
                              #("encoding", json.string("utf-8")),
                            ]),
                          ),
                        ]),
                      ]),
                    ),
                  ]),
                ),
              ]),
            ]),
          ),
        ]),
      ),
      #("sequenceNumber", json.int(7)),
    ])
    |> json.to_string

  let assert Ok(Some(#(commit_sha, 7))) =
    initial_summary.persist(
      storage,
      store.topic(tenant, document_id),
      body,
      1_700_000_000,
    )
  // `persist` writes objects only. The document actor writes the summary
  // pointer, and `refs/heads/<document>` is derived from that pointer, so no
  // ref is ever stored for this commit.
  git.get_ref(storage, tenant, git.summary_ref(document_id))
  |> should.equal(Error(store.NotFound))

  let assert Ok(commit_body) =
    git.fetch_commit(storage, store.topic(tenant, document_id), commit_sha)
  let assert Ok(commit_response) =
    git.commit_details_response(
      "http://localhost",
      tenant,
      commit_sha,
      commit_body,
    )
  commit_response
  |> json.to_string
  |> string.contains("\"message\":\"Initial summary\"")
  |> should.be_true
}

/// `levee-driver` posts the raw Fluid `ISummaryTree` — numeric `type` and a
/// `tree` map keyed by path — rather than the Routerlicious whole-summary
/// `entries` array. Levee's `process_initial_summary/3` matches on
/// `%{"type" => 1, "tree" => tree}`, so floodgate has to persist that shape too
/// or `levee-client` containers cannot be created.
pub fn persists_fluid_summary_tree_shape_test() -> Nil {
  let storage = {
    memory_store.new() |> should.be_ok
  }
  { store.open(storage) |> should.be_ok }
  let tenant = "fluid-shape-tenant"
  let document_id = "fluid-shape-doc"

  let blob_node = fn(content: String) {
    json.object([#("type", json.int(2)), #("content", json.string(content))])
  }
  let body =
    json.object([
      #(
        "summary",
        json.object([
          #("type", json.int(1)),
          #(
            "tree",
            json.object([
              #(
                ".app",
                json.object([
                  #("type", json.int(1)),
                  #("tree", json.object([#("value", blob_node("hello"))])),
                ]),
              ),
              #(
                ".protocol",
                json.object([
                  #("type", json.int(1)),
                  #(
                    "tree",
                    json.object([
                      #("attributes", blob_node("{\"sequenceNumber\":0}")),
                    ]),
                  ),
                ]),
              ),
            ]),
          ),
        ]),
      ),
      #("sequenceNumber", json.int(3)),
    ])
    |> json.to_string

  let assert Ok(Some(#(_commit_sha, 3))) =
    initial_summary.persist(
      storage,
      store.topic(tenant, document_id),
      body,
      1_700_000_000,
    )
  // `persist` writes objects only. The document actor writes the summary
  // pointer, and `refs/heads/<document>` is derived from that pointer, so no
  // ref is ever stored for this commit.
  git.get_ref(storage, tenant, git.summary_ref(document_id))
  |> should.equal(Error(store.NotFound))
}

/// A blob's `content` is `unknown` in the Fluid types; levee re-encodes a
/// non-string with `Jason.encode!/1` rather than rejecting it.
pub fn accepts_non_string_fluid_blob_content_test() -> Nil {
  let storage = {
    memory_store.new() |> should.be_ok
  }
  { store.open(storage) |> should.be_ok }
  let body =
    json.object([
      #(
        "summary",
        json.object([
          #("type", json.int(1)),
          #(
            "tree",
            json.object([
              #(
                ".app",
                json.object([
                  #("type", json.int(1)),
                  #(
                    "tree",
                    json.object([
                      #(
                        "structured",
                        json.object([
                          #("type", json.int(2)),
                          #("content", json.object([#("nested", json.int(1))])),
                        ]),
                      ),
                    ]),
                  ),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    ])
    |> json.to_string

  let assert Ok(Some(_)) =
    initial_summary.persist(storage, "json-content", body, 0)
  Nil
}

pub fn preserves_nested_json_content_and_blob_hashes_test() -> Nil {
  let content =
    "{\"empty\":{},\"items\":[null,true,false,7,1.25,\"text\\n\",[],{\"nested\":null}]}"
  assert_persisted_json_content(content, content)
  assert_persisted_json_content("null", "null")
}

pub fn preserves_json_bytes_at_map_size_boundary_test() -> Nil {
  list.each([31, 32, 33, 64], fn(size) {
    let fields =
      int.range(1, size + 1, [], fn(fields, number) {
        [#(int.to_string(number), json.int(number)), ..fields]
      })
      |> list.reverse
    let nested = json.object(fields)
    let content =
      json.object([#("nested", nested), ..fields])
      |> json.to_string
    assert_persisted_json_content(content, legacy_json_encoding(content))
  })
}

fn assert_persisted_json_content(content: String, expected: String) -> Nil {
  list.each(
    [
      #(
        "{\"summary\":{\"type\":1,\"tree\":{\".app\":{\"type\":1,\"tree\":{\"structured\":{\"type\":2,\"content\":"
          <> content
          <> "}}}}}}",
        ["structured"],
      ),
      #(
        "{\"summary\":{\"type\":\"tree\",\"entries\":[]},\"values\":"
          <> content
          <> ",\"sequenceNumber\":7}",
        [".protocol", "quorumValues"],
      ),
    ],
    fn(example) {
      let storage = memory_store.new() |> should.be_ok
      let topic = "nested-json"
      let assert Ok(Some(#(commit_sha, _))) =
        initial_summary.persist(storage, topic, example.0, 0)
      let #(sha, blob) = stored_blob(storage, topic, commit_sha, example.1)
      object.decode_blob(blob) |> should.equal(Ok(#(expected, "utf-8")))
      object.object_id(
        "blobs",
        json.object([
          #("content", json.string(expected)),
          #("encoding", json.string("utf-8")),
        ])
          |> json.to_string,
      )
      |> should.equal(Ok(sha))
    },
  )
}

pub fn validates_dynamic_json_nulls_and_mixed_values_test() -> Nil {
  dynamic.properties([
    #(
      dynamic.string("values"),
      dynamic.list([
        dynamic.nil(),
        dynamic.bool(True),
        dynamic.int(7),
        dynamic.float(1.25),
        dynamic.properties([#(dynamic.string("nested"), dynamic.nil())]),
      ]),
    ),
  ])
  |> decode.run(initial_summary.json_value_decoder())
  |> should.be_ok
  |> json.to_string
  |> should.equal("{\"values\":[null,true,7,1.25,{\"nested\":null}]}")
}

pub fn rejects_unsupported_dynamic_json_test() -> Nil {
  list.each(
    [
      dynamic.array([dynamic.int(1)]),
      dynamic.bit_array(<<255>>),
      dynamic.properties([#(dynamic.int(1), dynamic.string("value"))]),
    ]
      |> list.append(malformed_values()),
    fn(value) {
      decode.run(value, initial_summary.json_value_decoder())
      |> should.be_error
      decode.run(
        dynamic.properties([#(dynamic.string("nested"), value)]),
        initial_summary.json_value_decoder(),
      )
      |> should.be_error
    },
  )
}

pub fn rejects_malformed_json_before_storing_objects_test() -> Nil {
  let storage = memory_store.new() |> should.be_ok
  let must_not_write =
    store.Backend(..storage, put_object: fn(_, _, _) {
      panic as "Invalid input must be rejected before writing"
    })
  list.each(
    [
      "{\"summary\":{\"type\":1,\"tree\":{\"blob\":{\"type\":2,\"content\":undefined}}}}",
      "{\"summary\":{\"type\":\"tree\",\"entries\":[]},\"values\":[NaN]}",
      "{\"summary\":{\"type\":\"tree\",\"entries\":[]},\"values\":[1,]}",
      "{\"summary\":{\"type\":\"tree\",\"entries\":[]},\"values\":",
    ],
    fn(body) {
      initial_summary.persist(must_not_write, "malformed-json", body, 0)
      |> should.equal(Error(initial_summary.InvalidSummary))
    },
  )
}

fn stored_blob(
  storage: store.Backend,
  topic: String,
  commit_sha: String,
  path: List(String),
) -> #(String, String) {
  let commit =
    git.fetch_commit(storage, topic, commit_sha)
    |> should.be_ok
    |> object.decode_commit
    |> should.be_ok
  let sha =
    list.fold(path, commit.tree, fn(tree_sha, name) {
      let entries =
        git.fetch(storage, topic, tree_sha)
        |> should.be_ok
        |> object.decode_tree
        |> should.be_ok
      let entry =
        list.find(entries, fn(entry) { entry.path == name }) |> should.be_ok
      entry.sha
    })
  #(sha, git.fetch(storage, topic, sha) |> should.be_ok)
}

pub fn accepts_document_create_without_summary_test() -> Nil {
  initial_summary.persist(
    { memory_store.new() |> should.be_ok },
    "no-summary",
    "{}",
    0,
  )
  |> should.equal(Ok(None))
}

pub fn rejects_blob_as_summary_root_test() -> Nil {
  let body =
    "{\"summary\":{\"type\":\"blob\",\"content\":\"invalid\",\"encoding\":\"utf-8\"}}"
  initial_summary.persist(
    { memory_store.new() |> should.be_ok },
    "invalid-summary",
    body,
    0,
  )
  |> should.equal(Error(initial_summary.InvalidSummary))
}

pub fn initial_summary_write_failure_is_not_invalid_input_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let failing = store.Backend(..backend, put_object: fn(_, _, _) { Error(Nil) })
  initial_summary.persist(
    failing,
    store.topic("unavailable-summary", "document"),
    "{\"summary\":{\"type\":\"tree\",\"entries\":[]}}",
    0,
  )
  |> should.equal(Error(initial_summary.StorageUnavailable))
}

pub fn rejects_ambiguous_or_missing_entry_sources_test() -> Nil {
  list.each(
    [
      "{\"summary\":{\"type\":\"tree\",\"entries\":[{\"path\":\"file\",\"type\":\"blob\"}]}}",
      "{\"summary\":{\"type\":\"tree\",\"entries\":[{\"path\":\"file\",\"type\":\"blob\",\"id\":\"existing\",\"value\":{\"type\":\"blob\",\"content\":\"value\"}}]}}",
    ],
    fn(body) {
      initial_summary.persist(
        { memory_store.new() |> should.be_ok },
        "invalid-entry",
        body,
        0,
      )
      |> should.equal(Error(initial_summary.InvalidSummary))
    },
  )
}

pub fn accepts_an_entry_referencing_a_stored_object_test() -> Nil {
  let storage = {
    memory_store.new() |> should.be_ok
  }
  let topic = store.topic("reference-tenant", "reference-document")
  let assert Ok(blob) =
    git.create(storage, topic, "blobs", "{\"content\":\"stored\"}")
  let body =
    json.object([
      #(
        "summary",
        json.object([
          #("type", json.string("tree")),
          #(
            "entries",
            json.preprocessed_array([
              json.object([
                #("path", json.string("file")),
                #("type", json.string("blob")),
                #("id", json.string(blob)),
              ]),
            ]),
          ),
        ]),
      ),
    ])
    |> json.to_string
  let assert Ok(Some(_)) = initial_summary.persist(storage, topic, body, 0)
  Nil
}
