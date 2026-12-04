import exception
import floodgate/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string
import gleeunit/should
import shared_store_test_support as shared
import shelf
import shelf/bag
import shelf/set

pub fn shared_tables_keep_protected_reads_test() -> Nil {
  use backend, name, _directory <- shared.with_store
  shared.tables_protected(name) |> should.be_true
  store.put_ref(backend, "tenant", "main", "sha") |> should.equal(Ok(Nil))
  store.get_ref(backend, "tenant", "main") |> should.equal(Ok("sha"))
}

pub fn concurrent_ref_creates_have_one_winner_test() -> Nil {
  use backend, name, directory <- shared.with_store
  list.range(1, 20)
  |> list.each(fn(index) {
    let ref = "heads/" <> int.to_string(index)
    let #(first, second) =
      shared.concurrently(
        fn() { store.create_ref(backend, "tenant", ref, "first") },
        fn() { store.create_ref(backend, "tenant", ref, "second") },
      )
    [first, second] |> list.contains(Ok(True)) |> should.be_true
    [first, second] |> list.contains(Ok(False)) |> should.be_true
    let expected = case first {
      Ok(True) -> "first"
      _ -> "second"
    }
    store.get_ref(backend, "tenant", ref) |> should.equal(Ok(expected))
    store.create_ref(backend, "tenant", ref, expected)
    |> should.equal(Ok(False))
  })
  let refs = store.list_refs(backend, "tenant") |> should.be_ok
  list.length(refs) |> should.equal(20)
  shared.restart(name, directory)
  store.list_refs(backend, "tenant") |> should.equal(Ok(refs))
}

pub fn concurrent_ref_updates_agree_with_reopened_storage_test() -> Nil {
  use backend, name, directory <- shared.with_store
  list.range(1, 10)
  |> list.each(fn(_) {
    let #(first, second) =
      shared.concurrently(
        fn() { store.put_ref(backend, "tenant", "main", "first") },
        fn() { store.put_ref(backend, "tenant", "main", "second") },
      )
    first |> should.equal(Ok(Nil))
    second |> should.equal(Ok(Nil))
    let sha = store.get_ref(backend, "tenant", "main") |> should.be_ok
    ["first", "second"] |> list.contains(sha) |> should.be_true
    shared.restart(name, directory)
    store.get_ref(backend, "tenant", "main") |> should.equal(Ok(sha))
    store.list_refs(backend, "tenant")
    |> should.equal(Ok([#("main", sha)]))
  })
}

pub fn table_closed_before_insert_is_an_error_not_a_replayed_create_test() -> Nil {
  use backend, name, directory <- shared.with_store
  shared.crash_file(directory <> "/refs.dets") |> should.equal(Ok(Nil))

  // Persist an existing ref that the old owner's ETS has not loaded.
  let refs = open_refs(directory)
  set.insert(refs, #("tenant", "main"), "sha") |> should.equal(Ok(Nil))
  set.close(refs) |> should.equal(Ok(Nil))
  let finished = process.new_subject()
  let worker =
    process.spawn_unlinked(fn() {
      process.send(finished, store.create_ref(backend, "tenant", "main", "sha"))
    })
  use <- exception.defer(fn() { process.kill(worker) })
  // A dispatched TableClosed must surface, not enter the five-second retry.
  process.receive(finished, 1000) |> should.equal(Ok(Error(Nil)))
  shared.restart(name, directory)
  store.create_ref(backend, "tenant", "main", "sha")
  |> should.equal(Ok(False))
  store.get_ref(backend, "tenant", "main") |> should.equal(Ok("sha"))
}

pub fn partial_ref_index_failure_is_reported_and_repaired_test() -> Nil {
  use backend, name, directory <- shared.with_store
  shared.crash_file(directory <> "/refs_index.dets") |> should.equal(Ok(Nil))
  store.create_ref(backend, "tenant", "main", "sha")
  |> should.equal(Error(Nil))
  store.get_ref(backend, "tenant", "main") |> should.equal(Ok("sha"))
  shared.restart(name, directory)
  store.list_refs(backend, "tenant")
  |> should.equal(Ok([#("main", "sha")]))
  store.create_ref(backend, "tenant", "main", "sha")
  |> should.equal(Ok(False))

  shared.crash_file(directory <> "/refs_index.dets") |> should.equal(Ok(Nil))
  store.delete_ref(backend, "tenant", "main") |> should.equal(Error(Nil))
  store.get_ref(backend, "tenant", "main")
  |> should.equal(Error(store.NotFound))
  shared.restart(name, directory)
  store.get_ref(backend, "tenant", "main")
  |> should.equal(Error(store.NotFound))
  store.list_refs(backend, "tenant") |> should.equal(Ok([]))
}

pub fn stale_index_counts_do_not_hide_missing_refs_test() -> Nil {
  use backend, name, directory <- shared.with_store
  shared.stop(name, directory)
  let refs = open_refs(directory)
  set.insert(refs, #("tenant", "main"), "main-sha") |> should.be_ok
  set.insert(refs, #("tenant", "next"), "next-sha") |> should.be_ok
  set.close(refs) |> should.be_ok
  let index =
    shelf.config("floodgate_refs_index", "refs_index.dets", directory)
    |> shelf.write_mode(shelf.WriteThrough)
    |> bag.open_config(decode.string, decode.string)
    |> should.be_ok
  bag.insert(index, "tenant", "main") |> should.be_ok
  bag.insert(index, "tenant", "stale") |> should.be_ok
  bag.insert(index, "tenant", "also-stale") |> should.be_ok
  bag.close(index) |> should.be_ok

  shared.start(name, directory)
  let refs = store.list_refs(backend, "tenant") |> should.be_ok
  list.sort(refs, fn(a, b) { string.compare(a.0, b.0) })
  |> should.equal([#("main", "main-sha"), #("next", "next-sha")])
}

fn open_refs(directory: String) -> set.PSet(#(String, String), String) {
  let key = {
    use tenant <- decode.field(0, decode.string)
    use ref <- decode.field(1, decode.string)
    decode.success(#(tenant, ref))
  }
  shelf.config("floodgate_refs", "refs.dets", directory)
  |> shelf.write_mode(shelf.WriteThrough)
  |> set.open_config(key, decode.string)
  |> should.be_ok
}
