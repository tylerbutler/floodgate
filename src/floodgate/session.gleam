//// Per-document session registry — shared sequencing + op history across all
//// sockets on a `document:*` topic (beryl assigns are per-socket). Analogue of
//// levee's Elixir Session GenServer: sequence number assignment + delta catch-up history.
////
//// There is **one actor per document**, not one for all of them. Previously a
//// single actor sequenced every document through one mailbox, which made it
//// both a throughput bottleneck (a slow `create_initialized` — it runs the
//// initial-summary build inside the mailbox, hence its 15 s timeout — stalled
//// every other document) and a single crash domain (one crash discarded
//// `client_states` for every document at once, nacking every connected client
//// until it rejoined). Now a crash only resets one document's live client
//// states; the first later connection closes any unmatched durable joins.
////
//// Three collaborators, all private to this module's public API:
////
//// - **`floodgate/document_state`** — the `Document` record and the storage-only logic
////   that rebuilds it. Shared by the actor and by the read-only fallback below.
//// - **`floodgate/document_registry`** — topic → actor, in ETS. Read directly by the
////   calling process, so resolving a document costs no message hop.
//// - **the owner actor** (`OwnerMessage`) — starts document actors and inserts their
////   rows. Serialized, so get-or-start is atomic. It sits on the cold path only.
////
//// Recoverable startup, storage, and remote-call failures return `Result`.
//// The document actor retains its `topic` field as the durable storage key.
////
//// Read-only operations never *start* a document actor, and most involve no
//// process at all. `since` and `summary` read storage directly; `exists`,
//// `clients` and `roster` answer from the registry plus storage; only
//// `sequence_number` consults an actor when one exists, and then just to avoid
//// re-deriving a checkpoint it already holds. That matters because `exists` is
//// reachable from unauthenticated REST paths — routing reads through
//// get-or-start would let any `GET` on an unknown document spawn an actor.
////
//// The storage reads are only correct because every submit handler writes before
//// it acks (`2e59238`) and both backends' writes are synchronous. Reverse either
//// and a caller could be told an op was assigned, then fail to read it back.

import floodgate/document_registry
import floodgate/document_state.{type Document, Document}
import floodgate/git
import floodgate/initial_summary
import floodgate/memory_store
import floodgate/safe_call
import floodgate/store
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/factory_supervisor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/time/timestamp
import spillway/sequencing

/// Allow a cold storage open (10 s) and a write-through retry (5 s).
pub const call_timeout_ms = 15_000

/// A handle onto a document session.
///
/// This holds the registry owner's registered *name*, not any `Subject`, so a
/// supervised restart is transparent to every holder. Capturing a Subject
/// instead — which is what this did before gap 1.1 — meant a restarted actor was
/// unreachable by the already-registered channel, so a crash took the whole
/// service down permanently rather than for the length of a restart.
///
/// The same name doubles as the ETS table name for the document registry; see
/// `document_registry.from_name` for why that is the right atom to reuse.
pub opaque type Session {
  Session(name: process.Name(OwnerMessage), storage: store.Backend)
}

/// Resolve the current registry owner. Called per request rather than cached, so
/// the handle survives a restart.
fn owner_subject(session: Session) -> Subject(OwnerMessage) {
  process.named_subject(session.name)
}

fn registry(session: Session) -> document_registry.Registry(Subject(Message)) {
  document_registry.from_name(session.name)
}

/// How a client asked to connect. Writers join the sequencing quorum with a
/// durable join op; readers only appear in presence. The wire carries this as
/// the IConnect `mode` string — see `mode_to_string`.
pub type Mode {
  Read
  Write
}

/// The wire encoding of a `Mode`, as IConnect/IClient's `mode` field spells it.
pub fn mode_to_string(mode: Mode) -> String {
  case mode {
    Read -> "read"
    Write -> "write"
  }
}

pub type Message {
  Dispatch(request: Message, admitted: Subject(Nil))
  Create(topic: String, reply: Subject(Result(Bool, Nil)))
  CreateInitialized(
    topic: String,
    build: fn() -> Result(Option(#(String, Int)), initial_summary.PersistError),
    reply: Subject(Result(CreateInitializedResult, Nil)),
  )
  Connect(
    topic: String,
    client_id: String,
    mode: Mode,
    client: String,
    join_data: String,
    timestamp: Int,
    owner: Option(ClientOwner),
    reply: Subject(Result(ConnectionResult, Nil)),
  )
  Join(topic: String, client_id: String, reply: Subject(Result(Bool, Nil)))
  JoinPresence(
    topic: String,
    client_id: String,
    mode: Mode,
    reply: Subject(Result(Bool, Nil)),
  )
  JoinSequenced(
    topic: String,
    client_id: String,
    data: String,
    timestamp: Int,
    reply: Subject(Result(JoinResult, Nil)),
  )
  Leave(topic: String, client_id: String)
  LeavePresence(topic: String, client_id: String)
  LeaveSequenced(
    topic: String,
    client_id: String,
    timestamp: Int,
    reply: Subject(Result(LeaveResult, Nil)),
  )
  Submit(
    topic: String,
    client_id: String,
    client_sequence_number: Int,
    reference_sequence_number: Int,
    contents: String,
    reply: Subject(Result(SubmitResult, Nil)),
  )
  SubmitMessage(
    topic: String,
    client_id: String,
    client_sequence_number: Int,
    reference_sequence_number: Int,
    build: fn(Int, Int) -> String,
    delivered: fn(List(#(Int, String))) -> Nil,
    reply: Subject(Result(SubmitMessageResult, Nil)),
  )
  SubmitSummary(
    topic: String,
    client_id: String,
    client_sequence_number: Int,
    reference_sequence_number: Int,
    contents: String,
    response_contents: String,
    handle: Option(String),
    reply: Subject(Result(SubmitSummaryResult, Nil)),
  )
  SubmitSummaryMessages(
    topic: String,
    client_id: String,
    client_sequence_number: Int,
    reference_sequence_number: Int,
    build: fn(Int, Int, Int, List(#(String, String)), #(String, Int)) ->
      #(String, String, Option(String)),
    delivered: fn(List(#(Int, String))) -> Nil,
    reply: Subject(Result(SubmitSummaryMessagesResult, Nil)),
  )
  Clients(topic: String, reply: Subject(List(String)))
  Roster(topic: String, reply: Subject(List(#(String, String))))
  Exists(topic: String, reply: Subject(Result(Bool, Nil)))
  SequenceNumber(topic: String, reply: Subject(Result(Int, Nil)))
  InitializeSummary(
    topic: String,
    handle: String,
    sequence_number: Int,
    reply: Subject(Result(Nil, Nil)),
  )
  SetSummary(
    topic: String,
    handle: String,
    sequence_number: Int,
    reply: Subject(Result(Nil, Nil)),
  )
  PublishedSummary(
    reply: Subject(Result(Option(#(String, Int)), git.PublicationError)),
  )
  WriteHeadRef(
    tenant: String,
    ref: String,
    sha: String,
    create: Bool,
    own_head: Bool,
    reply: Subject(RefWriteResult),
  )
  UpdateClientReferenceSequenceNumber(
    topic: String,
    client_id: String,
    reference_sequence_number: Int,
  )
  /// Self-scheduled: stop if nobody is connected and nothing has touched this
  /// document within the idle window. See `idle`.
  Sweep
  RetireEmpty(generation: Int)
  ClientDown(process.Down)
}

pub opaque type ClientOwner {
  ClientOwner(
    pid: process.Pid,
    client_id: String,
    mode: Mode,
    cleanup: fn() -> Nil,
    departed: fn(Option(#(Int, String))) -> Nil,
  )
}

/// Messages to the registry owner. Only ever sent on the cold path — an
/// established document is resolved straight from ETS.
pub opaque type OwnerMessage {
  EnsureStarted(topic: String, reply: Subject(Result(Subject(Message), Nil)))
  ChildDown(process.Down)
}

/// What a document actor needs to run: its topic, the shared storage backend,
/// the registry it must remove itself from on shutdown, and the idle window.
type DocumentArgument =
  #(String, store.Backend, document_registry.Registry(Subject(Message)), Int)

type DocumentFactory =
  process.Name(factory_supervisor.Message(DocumentArgument, Subject(Message)))

pub type SubmitResult {
  Assigned(sequence_number: Int, minimum_sequence_number: Int)
  Rejected(current_sequence_number: Int)
}

pub type CreateInitializedResult {
  Created
  AlreadyExists
  InvalidInitialSummary
}

pub type SubmitMessageResult {
  MessageAssigned(
    sequence_number: Int,
    minimum_sequence_number: Int,
    message: String,
  )
  MessageRejected(current_sequence_number: Int)
}

pub type JoinResult {
  Joined(
    existing: Bool,
    sequence_number: Int,
    minimum_sequence_number: Int,
    message: String,
  )
}

/// How the session admitted the connecting client. A writer's join is
/// sequenced as a durable op, which every writer has and no reader does — so
/// the op rides on the variant instead of an `Option` that would let a
/// writer-without-join-op be represented.
pub type Membership {
  Writer(sequence_number: Int, message: String)
  Reader
}

pub type ConnectionResult {
  Connected(
    existing: Bool,
    roster: List(#(String, String)),
    initial_ops: List(#(Int, String)),
    summary_handle: String,
    summary_sequence_number: Int,
    current_sequence_number: Int,
    recovery: List(#(Int, String)),
    membership: Membership,
  )
}

pub type LeaveResult {
  Left(sequence_number: Int, minimum_sequence_number: Int, message: String)
}

pub type SubmitSummaryResult {
  SummaryAssigned(
    summary_sequence_number: Int,
    response_sequence_number: Int,
    minimum_sequence_number: Int,
  )
  SummaryRejected(current_sequence_number: Int)
}

pub type RefWriteResult {
  RefWritten
  RefConflict
  RefReserved
  RefUnavailable
}

pub type SubmitSummaryMessagesResult {
  SummaryMessagesAssigned(
    summary_sequence_number: Int,
    response_sequence_number: Int,
    minimum_sequence_number: Int,
    summary_message: String,
    response_message: String,
  )
  SummaryMessagesRejected(current_sequence_number: Int)
}

/// A document actor's state. `None` means nothing is cached yet, which is the
/// exact analogue of a topic being absent from the old single actor's document
/// dict — including for the `existing` flag, which must distinguish "we have
/// this in memory" from "storage has it".
type DocumentState {
  /// Replaying the full durable log is needed only before the first connection
  /// handled by this actor. Other messages may populate `document` first.
  DocumentState(
    self: Subject(Message),
    document: Option(Document),
    membership_reconciled: Bool,
    retirement_generation: Int,
    client_monitors: dict.Dict(process.Monitor, ClientOwner),
  )
}

/// Allocate a fresh name for a session's registry owner.
pub fn new_name() -> process.Name(OwnerMessage) {
  process.new_name("floodgate_session")
}

/// A handle onto the session registered at `name`, which need not be running
/// yet — this is what lets the handle be built before the supervisor starts the
/// actor, and stay valid across restarts.
pub fn from_name(
  name: process.Name(OwnerMessage),
  storage: store.Backend,
) -> Session {
  Session(name, storage)
}

/// Start the registry owner under `name`.
///
/// `store.open` is a no-op for both backends. Their lifecycle is started before
/// this actor by `store.supervise`, so a session restart cannot disturb it.
fn start_owner(
  name: process.Name(OwnerMessage),
  storage: store.Backend,
  factory: DocumentFactory,
) -> Result(actor.Started(Subject(OwnerMessage)), actor.StartError) {
  use Nil <- result.try(
    store.open(storage)
    |> result.map_error(fn(_) { actor.InitFailed("Storage is unavailable") }),
  )
  let registry = document_registry.from_name(name)
  // Read once, at start, and passed to every document actor: the sweep cadence
  // and the window it enforces must agree, and re-reading per sweep would let
  // them disagree.
  let idle_ms = idle_document_ms()
  actor.new_with_initialiser(1000, fn(self) {
    // The table belongs to this process, so it dies with it. That is what the
    // OneForAll pairing in `child_spec` restarts the factory and owner together,
    // taking every now-unreachable document actor down with the registry.
    document_registry.open(registry)
    let selector =
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(ChildDown)
    actor.initialised(OwnerState(
      registry: registry,
      storage: storage,
      factory: factory,
      idle_ms: idle_ms,
      monitors: dict.new(),
    ))
    |> actor.selecting(selector)
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(handle_owner)
  |> actor.named(name)
  |> actor.start
}

/// Documents with no connected clients are dropped after roughly this long,
/// overridable via FLOODGATE_DOC_IDLE_MS; `0` disables eviction.
///
/// Without it the cache only ever grew: a server that had seen a million documents
/// held a million `Document`s, each with up to `max_history_size` ops, whether or not
/// anyone was still using them.
fn idle_document_ms() -> Int {
  case int.parse(getenv("FLOODGATE_DOC_IDLE_MS", "")) {
    Ok(value) if value >= 0 -> value
    Ok(_) | Error(_) -> 300_000
  }
}

/// Sweeps run at half the idle window, so a document is dropped between one and
/// two windows after its last use — the same relationship beryl uses between its
/// heartbeat timeout and its check interval.
fn schedule_sweep(self: Subject(Message), idle_ms: Int) -> Nil {
  case idle_ms {
    0 -> Nil
    _ -> {
      let _ = process.send_after(self, int.max(idle_ms / 2, 1), Sweep)
      Nil
    }
  }
}

/// Whether this document actor should stop: nothing cached, or nobody connected
/// and untouched for a full idle window.
///
/// Safe because stopping is only a cache drop — `document_state.rehydrate` rebuilds
/// sequence state and summary from storage when the document is next touched,
/// and the condition guarantees there are no `client_states` or roster entries
/// to lose. It is the same code path a crash already exercises.
fn idle(state: DocumentState, idle_ms: Int) -> Bool {
  case state.document {
    None -> True
    Some(document) ->
      dict.is_empty(document.presence)
      && document.last_touched_ms <= document_state.now_ms() - idle_ms
  }
}

/// Supervisable child specification for a session.
///
/// This is a `OneForAll` pair — the factory, then the registry owner — so the
/// owner cannot accept work before the factory starts. The owner owns the
/// registry's ETS table, so if it dies the table dies with it and every running
/// document actor becomes unreachable; restarting the factory with it takes
/// those actors down rather than leaving them holding state nobody can find.
///
/// Per-document state is rebuilt lazily from persisted ops and summaries, so a
/// restart recovers each document's sequence state on next touch. Connected
/// clients' `client_states` do not survive, so their next `submitOp` is nacked
/// as an unknown client until they rejoin — the same contract levee has when its
/// per-document session restarts.
pub fn child_spec(
  name: process.Name(OwnerMessage),
  storage: store.Backend,
) -> supervision.ChildSpecification(static_supervisor.Supervisor) {
  // Allocated here rather than by the caller because it is created once per
  // session and never dynamically — the ChildSpecification holds this closure,
  // so a supervised restart reuses the same name rather than minting another.
  let factory = new_factory_name()
  static_supervisor.new(static_supervisor.OneForAll)
  |> static_supervisor.add(document_factory(factory))
  |> static_supervisor.add(
    supervision.worker(fn() { start_owner(name, storage, factory) }),
  )
  |> static_supervisor.supervised
}

fn new_factory_name() -> DocumentFactory {
  process.new_name("floodgate_documents")
}

/// The factory the owner starts document actors from.
///
/// `Temporary` is deliberate: a restarted child would get a fresh `Subject` that
/// the registry row could not know about. Letting it stay dead is both simpler
/// and better — the owner drops the row and the next lookup starts a new actor
/// that rehydrates from storage, which is exactly the documented restart
/// contract, now scoped to one document.
fn document_factory(
  factory: DocumentFactory,
) -> supervision.ChildSpecification(
  factory_supervisor.Supervisor(DocumentArgument, Subject(Message)),
) {
  factory_supervisor.worker_child(start_document)
  |> factory_supervisor.restart_strategy(supervision.Temporary)
  |> factory_supervisor.named(factory)
  |> factory_supervisor.supervised
}

/// Start an *unsupervised* session over a fresh, ephemeral in-memory backend.
/// For tests; a runtime should supervise via `child_spec`.
pub fn start() -> Result(Session, actor.StartError) {
  use storage <- result.try(memory_store.new())
  start_with_backend(storage)
}

/// Start an *unsupervised* session over the supplied backend. For tests; a
/// runtime should supervise via `child_spec`.
pub fn start_with_backend(
  storage: store.Backend,
) -> Result(Session, actor.StartError) {
  use Nil <- result.try(
    store.open(storage)
    |> result.map_error(fn(_) { actor.InitFailed("Storage is unavailable") }),
  )
  let name = new_name()
  let factory = new_factory_name()
  use _ <- result.try(
    static_supervisor.new(static_supervisor.OneForAll)
    |> static_supervisor.add(document_factory(factory))
    |> static_supervisor.add(
      supervision.worker(fn() { start_owner(name, storage, factory) }),
    )
    |> store.start_supervisor,
  )
  Ok(from_name(name, storage))
}

pub fn storage(session: Session) -> store.Backend {
  session.storage
}

/// The pid currently registered under the session's name, if the registry owner
/// is running. For supervision tests and diagnostics.
pub fn owner(session: Session) -> Result(process.Pid, Nil) {
  process.subject_owner(owner_subject(session))
}

/// The pid of the actor currently serving `topic`, if one is running. `Error`
/// means the document is not in memory, not that it does not exist. For
/// supervision tests and diagnostics.
pub fn document_owner(
  session: Session,
  topic: String,
) -> Result(process.Pid, Nil) {
  case document_registry.lookup(registry(session), topic) {
    Ok(subject) -> process.subject_owner(subject)
    Error(Nil) -> Error(Nil)
  }
}

// ── Routing ────────────────────────────────────────────────────────────────
//
// Two ways to reach a document, and which one an operation uses is decided by a
// mechanical test on the old single-actor code: did the handler continue with a
// *modified* state?
//
// - Mutating handlers use `call_document`, which starts an actor if there isn't one.
// - Non-mutating handlers use `send_document` or answer from storage directly, so
//   they never bring a document into memory. Reading must not be able to
//   allocate, or any `GET` on an unknown document would spawn an actor.

/// Resolve the actor for `topic`, starting one if there isn't one.
///
/// The ETS read is the fast path and happens right here in the calling process.
/// Only a miss costs a message, and only to the owner, which serializes starts
/// so two callers racing on the same cold document cannot produce two actors.
fn resolve(session: Session, topic: String) -> Result(Subject(Message), Nil) {
  case document_registry.lookup(registry(session), topic) {
    Ok(subject) -> Ok(subject)
    Error(Nil) -> start_document_actor(session, topic)
  }
}

fn start_document_actor(
  session: Session,
  topic: String,
) -> Result(Subject(Message), Nil) {
  safe_call.call(owner_subject(session), call_timeout_ms, EnsureStarted(
    topic,
    _,
  ))
  |> result.replace_error(Nil)
  |> result.flatten
}

/// Retry once only with proof that the actor never admitted the request.
fn call_document(
  session: Session,
  topic: String,
  timeout: Int,
  make: fn(Subject(reply)) -> Message,
) -> Result(reply, Nil) {
  use subject <- result.try(resolve(session, topic))
  case
    safe_call.call_admitted(subject, timeout, fn(reply, admitted) {
      Dispatch(make(reply), admitted)
    })
  {
    Ok(value) -> Ok(value)
    Error(safe_call.NotDispatched) -> {
      use replacement <- result.try(start_document_actor(session, topic))
      safe_call.call_admitted(replacement, timeout, fn(reply, admitted) {
        Dispatch(make(reply), admitted)
      })
      |> result.replace_error(Nil)
    }
    Error(_) -> Error(Nil)
  }
}

/// Publication callbacks and initial builds must not run twice after a
/// document process fails partway through a durable write.
fn call_document_once(
  session: Session,
  topic: String,
  timeout: Int,
  make: fn(Subject(reply)) -> Message,
) -> Result(reply, Nil) {
  call_document(session, topic, timeout, make)
}

fn subject_is_alive(subject: Subject(Message)) -> Bool {
  case process.subject_owner(subject) {
    Ok(pid) -> process.is_alive(pid)
    Error(Nil) -> False
  }
}

/// Fire-and-forget to a document that is already in memory, dropping the
/// message if it is not. Only for messages whose effect on a document nobody has
/// loaded would be nil anyway.
fn send_document(session: Session, topic: String, message: Message) -> Nil {
  case document_registry.lookup(registry(session), topic) {
    Ok(subject) -> process.send(subject, message)
    Error(Nil) -> Nil
  }
}

pub fn create(session: Session, topic: String) -> Result(Bool, Nil) {
  call_document(session, topic, call_timeout_ms, Create(topic, _))
  |> result.flatten
}

pub fn create_initialized(
  session: Session,
  topic: String,
  build: fn() -> Result(Option(#(String, Int)), initial_summary.PersistError),
) -> Result(CreateInitializedResult, Nil) {
  call_document_once(session, topic, call_timeout_ms, CreateInitialized(
    topic,
    build,
    _,
  ))
  |> result.flatten
}

pub fn join(
  session: Session,
  topic: String,
  client_id: String,
) -> Result(Bool, Nil) {
  call_document(session, topic, call_timeout_ms, Join(topic, client_id, _))
  |> result.flatten
}

pub fn connect(
  session: Session,
  topic: String,
  client_id: String,
  mode: Mode,
  client: String,
  join_data: String,
  timestamp: Int,
) -> Result(ConnectionResult, Nil) {
  connect_with_owner(
    session,
    topic,
    client_id,
    mode,
    client,
    join_data,
    timestamp,
    None,
  )
}

/// Connect from the owning channel process. Its death removes live membership
/// even when the runtime cannot run the channel's termination callback.
pub fn connect_owned(
  session: Session,
  topic: String,
  client_id: String,
  mode: Mode,
  client: String,
  join_data: String,
  timestamp: Int,
  cleanup: fn() -> Nil,
  departed: fn(Option(#(Int, String))) -> Nil,
) -> Result(ConnectionResult, Nil) {
  let owner = ClientOwner(process.self(), client_id, mode, cleanup, departed)
  connect_with_owner(
    session,
    topic,
    client_id,
    mode,
    client,
    join_data,
    timestamp,
    Some(owner),
  )
}

fn connect_with_owner(
  session: Session,
  topic: String,
  client_id: String,
  mode: Mode,
  client: String,
  join_data: String,
  timestamp: Int,
  owner: Option(ClientOwner),
) -> Result(ConnectionResult, Nil) {
  call_document(session, topic, call_timeout_ms, Connect(
    topic,
    client_id,
    mode,
    client,
    join_data,
    timestamp,
    owner,
    _,
  ))
  |> result.flatten
}

pub fn join_presence(
  session: Session,
  topic: String,
  client_id: String,
  mode: Mode,
) -> Result(Bool, Nil) {
  call_document(session, topic, call_timeout_ms, JoinPresence(
    topic,
    client_id,
    mode,
    _,
  ))
  |> result.flatten
}

pub fn join_sequenced(
  session: Session,
  topic: String,
  client_id: String,
  data: String,
  timestamp: Int,
) -> Result(JoinResult, Nil) {
  call_document(session, topic, call_timeout_ms, JoinSequenced(
    topic,
    client_id,
    data,
    timestamp,
    _,
  ))
  |> result.flatten
}

pub fn submit(
  session: Session,
  topic: String,
  client_id: String,
  client_sequence_number: Int,
  reference_sequence_number: Int,
  contents: String,
) -> Result(SubmitResult, Nil) {
  call_document(session, topic, call_timeout_ms, Submit(
    topic,
    client_id,
    client_sequence_number,
    reference_sequence_number,
    contents,
    _,
  ))
  |> result.flatten
}

pub fn submit_message(
  session: Session,
  topic: String,
  client_id: String,
  client_sequence_number: Int,
  reference_sequence_number: Int,
  build: fn(Int, Int) -> String,
) -> Result(SubmitMessageResult, Nil) {
  submit_message_delivered(
    session,
    topic,
    client_id,
    client_sequence_number,
    reference_sequence_number,
    build,
    fn(_) { Nil },
  )
}

/// Delivery runs in sequencing order after durability, even after timeout.
pub fn submit_message_delivered(
  session: Session,
  topic: String,
  client_id: String,
  client_sequence_number: Int,
  reference_sequence_number: Int,
  build: fn(Int, Int) -> String,
  delivered: fn(List(#(Int, String))) -> Nil,
) -> Result(SubmitMessageResult, Nil) {
  call_document(session, topic, call_timeout_ms, SubmitMessage(
    topic,
    client_id,
    client_sequence_number,
    reference_sequence_number,
    build,
    delivered,
    _,
  ))
  |> result.flatten
}

pub fn submit_summary(
  session: Session,
  topic: String,
  client_id: String,
  client_sequence_number: Int,
  reference_sequence_number: Int,
  contents: String,
  response_contents: String,
  handle: Option(String),
) -> Result(SubmitSummaryResult, Nil) {
  call_document_once(session, topic, call_timeout_ms, SubmitSummary(
    topic,
    client_id,
    client_sequence_number,
    reference_sequence_number,
    contents,
    response_contents,
    handle,
    _,
  ))
  |> result.flatten
}

pub fn submit_summary_messages(
  session: Session,
  topic: String,
  client_id: String,
  client_sequence_number: Int,
  reference_sequence_number: Int,
  build: fn(Int, Int, Int, List(#(String, String)), #(String, Int)) ->
    #(String, String, Option(String)),
) -> Result(SubmitSummaryMessagesResult, Nil) {
  submit_summary_messages_delivered(
    session,
    topic,
    client_id,
    client_sequence_number,
    reference_sequence_number,
    build,
    fn(_) { Nil },
  )
}

/// Keep summary delivery independent of the requesting channel's lifetime.
pub fn submit_summary_messages_delivered(
  session: Session,
  topic: String,
  client_id: String,
  client_sequence_number: Int,
  reference_sequence_number: Int,
  build: fn(Int, Int, Int, List(#(String, String)), #(String, Int)) ->
    #(String, String, Option(String)),
  delivered: fn(List(#(Int, String))) -> Nil,
) -> Result(SubmitSummaryMessagesResult, Nil) {
  call_document_once(session, topic, call_timeout_ms, SubmitSummaryMessages(
    topic,
    client_id,
    client_sequence_number,
    reference_sequence_number,
    build,
    delivered,
    _,
  ))
  |> result.flatten
}

pub fn leave(session: Session, topic: String, client_id: String) -> Nil {
  send_document(session, topic, Leave(topic, client_id))
}

pub fn leave_presence(
  session: Session,
  topic: String,
  client_id: String,
) -> Nil {
  send_document(session, topic, LeavePresence(topic, client_id))
}

pub fn leave_sequenced(
  session: Session,
  topic: String,
  client_id: String,
  timestamp: Int,
) -> Result(LeaveResult, Nil) {
  call_document(session, topic, call_timeout_ms, LeaveSequenced(
    topic,
    client_id,
    timestamp,
    _,
  ))
  |> result.flatten
}

/// Ops after `sequence_number`, straight from storage — no process involved.
///
/// Safe because every submit handler now writes before it acks, and both
/// backends' writes are synchronous (`memory_store` blocks on a safe call,
/// `shelf_store` inserts into ETS/DETS inline). So anything a caller has been
/// told was assigned is already readable here. This briefly routed through the
/// document's actor instead, to close the window the two mis-ordered handlers
/// left open before `2e59238`; fixing the order removed the reason.
pub fn since(
  session: Session,
  topic: String,
  sequence_number: Int,
) -> Result(List(#(Int, String)), Nil) {
  store.get_ops(session.storage, topic)
  |> result.map(list.filter(_, fn(op) { op.0 > sequence_number }))
}

pub fn clients(session: Session, topic: String) -> Result(List(String), Nil) {
  case document_registry.lookup(registry(session), topic) {
    Ok(subject) ->
      safe_call.call(subject, call_timeout_ms, Clients(topic, _))
      |> result.replace_error(Nil)
    // A document with no actor has no presence: `document_state.rehydrate` starts
    // with an empty roster, so the old code's answer here was `[]` too.
    Error(Nil) -> Ok([])
  }
}

pub fn roster(
  session: Session,
  topic: String,
) -> Result(List(#(String, String)), Nil) {
  case document_registry.lookup(registry(session), topic) {
    Ok(subject) ->
      safe_call.call(subject, call_timeout_ms, Roster(topic, _))
      |> result.replace_error(Nil)
    Error(Nil) -> Ok([])
  }
}

/// Whether the document exists, in memory or in storage.
///
/// Deliberately allocation-free — this is reachable from REST paths that do not
/// require a document to exist, so it must not be able to spawn an actor.
pub fn exists(session: Session, topic: String) -> Result(Bool, Nil) {
  case document_registry.lookup(registry(session), topic) {
    Ok(subject) ->
      case
        safe_call.call_admitted(subject, call_timeout_ms, fn(reply, admitted) {
          Dispatch(Exists(topic, reply), admitted)
        })
      {
        Ok(value) -> value
        Error(safe_call.NotDispatched) ->
          document_state.stored_document_exists(session.storage, topic)
        Error(_) -> Error(Nil)
      }
    Error(Nil) -> document_state.stored_document_exists(session.storage, topic)
  }
}

pub fn sequence_number(session: Session, topic: String) -> Result(Int, Nil) {
  case document_registry.lookup(registry(session), topic) {
    Ok(subject) ->
      case
        safe_call.call_admitted(subject, call_timeout_ms, fn(reply, admitted) {
          Dispatch(SequenceNumber(topic, reply), admitted)
        })
      {
        Ok(value) -> value
        Error(safe_call.NotDispatched) -> stored_sequence_number(session, topic)
        Error(_) -> Error(Nil)
      }
    // Same rebuild the actor would do on its first touch, without keeping it.
    Error(Nil) -> stored_sequence_number(session, topic)
  }
}

fn stored_sequence_number(session: Session, topic: String) -> Result(Int, Nil) {
  document_state.rehydrate(session.storage, topic)
  |> result.map(fn(document) { document.sequence_state.sequence_number })
  |> result.replace_error(Nil)
}

/// Set the stored summary pointer.
///
/// Synchronous, like `initialize_summary` and unlike the other `process.send`
/// messages, because it is the only fire-and-forget message with a *durable*
/// effect. While it was async, `summary` could not read storage directly — the
/// read raced the write it had just asked for.
pub fn set_summary(
  session: Session,
  topic: String,
  handle: String,
  sequence_number: Int,
) -> Result(Nil, Nil) {
  call_document(session, topic, call_timeout_ms, SetSummary(
    topic,
    handle,
    sequence_number,
    _,
  ))
  |> result.flatten
}

/// Advance a client's reference sequence number without sequencing an op, so
/// an idle client still lets the minimum sequence number move. Fire-and-forget,
/// mirroring levee's `Session.update_client_rsn` cast.
pub fn update_client_reference_sequence_number(
  session: Session,
  topic: String,
  client_id: String,
  reference_sequence_number: Int,
) -> Nil {
  send_document(
    session,
    topic,
    UpdateClientReferenceSequenceNumber(
      topic,
      client_id,
      reference_sequence_number,
    ),
  )
}

pub fn initialize_summary(
  session: Session,
  topic: String,
  handle: String,
  sequence_number: Int,
) -> Result(Nil, Nil) {
  call_document(session, topic, call_timeout_ms, InitializeSummary(
    topic,
    handle,
    sequence_number,
    _,
  ))
  |> result.flatten
}

/// The stored pointer can lag a durable ack after an interrupted publication.
/// Use `published_summary` for an authorized read that must finish recovery.
pub fn summary(
  session: Session,
  topic: String,
) -> Result(#(String, Int), store.ReadError) {
  store.get_summary(session.storage, topic)
}

/// Call only after authorization. Unknown documents stay cold: this starts an
/// actor only for a document that storage or the registry already knows.
pub fn published_summary(
  session: Session,
  topic: String,
) -> Result(Option(#(String, Int)), git.PublicationError) {
  use stored <- result.try(
    document_state.stored_document_exists(session.storage, topic)
    |> result.replace_error(git.StorageUnavailable),
  )
  case
    stored || result.is_ok(document_registry.lookup(registry(session), topic))
  {
    False -> Ok(None)
    True ->
      call_document_once(session, topic, call_timeout_ms, PublishedSummary)
      |> result.replace_error(git.StorageUnavailable)
      |> result.flatten
  }
}

pub fn write_ref(
  session: Session,
  tenant: String,
  caller_document: String,
  ref: String,
  sha: String,
  create: Bool,
) -> RefWriteResult {
  case git.head_document(ref) {
    None -> write_generic_ref(session.storage, tenant, ref, sha, create)
    Some(document_id) ->
      call_document_once(
        session,
        store.topic(tenant, document_id),
        call_timeout_ms,
        WriteHeadRef(
          tenant,
          ref,
          sha,
          create,
          document_id == caller_document,
          _,
        ),
      )
      |> result.unwrap(RefUnavailable)
  }
}

fn write_generic_ref(
  storage: store.Backend,
  tenant: String,
  ref: String,
  sha: String,
  create: Bool,
) -> RefWriteResult {
  let outcome = case create {
    True -> git.create_ref(storage, tenant, ref, sha)
    False ->
      git.put_ref(storage, tenant, ref, sha) |> result.map(fn(_) { True })
  }
  case outcome {
    Ok(True) -> RefWritten
    Ok(False) -> RefConflict
    Error(Nil) -> RefUnavailable
  }
}

/// How many documents are currently held in memory. Documents are a cache over
/// storage, so this is bounded by the idle timers rather than by the number of
/// documents the server has ever seen. For tests and diagnostics.
///
/// Now a direct ETS read of the registry's size rather than a process call,
/// since one live actor is exactly one cached document.
pub fn cached_documents(session: Session) -> Int {
  document_registry.size(registry(session))
}

// ── The registry owner ─────────────────────────────────────────────────────

type OwnerState {
  OwnerState(
    registry: document_registry.Registry(Subject(Message)),
    storage: store.Backend,
    factory: DocumentFactory,
    idle_ms: Int,
    /// Monitor → the topic it was taken for, so a `DOWN` can find the row to
    /// clean up.
    monitors: dict.Dict(process.Monitor, String),
  )
}

fn handle_owner(
  state: OwnerState,
  message: OwnerMessage,
) -> actor.Next(OwnerState, OwnerMessage) {
  case message {
    EnsureStarted(topic, reply) ->
      // Re-check under serialization: two callers can both miss the ETS read and
      // both land here, and the second must get the first one's actor rather
      // than starting a duplicate. This is why starts go through one process.
      case document_registry.lookup(state.registry, topic) {
        Ok(subject) -> {
          case subject_is_alive(subject) {
            True -> {
              process.send(reply, Ok(subject))
              actor.continue(state)
            }
            False -> {
              document_registry.delete(state.registry, topic)
              start_child(state, topic, reply)
            }
          }
        }
        Error(Nil) -> start_child(state, topic, reply)
      }
    ChildDown(down) ->
      case down {
        process.ProcessDown(monitor:, pid:, ..) ->
          case dict.get(state.monitors, monitor) {
            Ok(topic) -> {
              // Only clear the row if it still points at the process that died.
              // A document that stopped and was immediately restarted has a live
              // actor under the same topic, and deleting its row here would
              // orphan it.
              case document_registry.lookup(state.registry, topic) {
                Ok(current) ->
                  case process.subject_owner(current) == Ok(pid) {
                    True -> document_registry.delete(state.registry, topic)
                    False -> Nil
                  }
                Error(Nil) -> Nil
              }
              actor.continue(
                OwnerState(
                  ..state,
                  monitors: dict.delete(state.monitors, monitor),
                ),
              )
            }
            Error(Nil) -> actor.continue(state)
          }
        process.PortDown(..) -> actor.continue(state)
      }
  }
}

fn start_child(
  state: OwnerState,
  topic: String,
  reply: Subject(Result(Subject(Message), Nil)),
) -> actor.Next(OwnerState, OwnerMessage) {
  let argument = #(topic, state.storage, state.registry, state.idle_ms)
  case
    recover_factory_start(fn() {
      factory_supervisor.start_child(
        factory_supervisor.get_by_name(state.factory),
        argument,
      )
    })
  {
    Ok(started) -> {
      document_registry.insert(state.registry, topic, started.data)
      let monitor = process.monitor(started.pid)
      process.send(reply, Ok(started.data))
      actor.continue(
        OwnerState(
          ..state,
          monitors: dict.insert(state.monitors, monitor, topic),
        ),
      )
    }
    Error(_) -> {
      process.send(reply, Error(Nil))
      actor.continue(state)
    }
  }
}

// Preserve the typed child start result; recover only supervisor call failures.
// A timeout is indeterminate: this adapter never retries or replays the start.
@external(erlang, "floodgate_ffi", "recover_factory_start")
fn recover_factory_start(
  start: fn() -> Result(actor.Started(data), actor.StartError),
) -> Result(actor.Started(data), actor.StartError)

// ── The document actor ─────────────────────────────────────────────────────

/// Start the actor for one document. The factory's template, so this is only
/// ever called by the owner via `factory_supervisor.start_child`.
fn start_document(
  argument: DocumentArgument,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  let #(topic, storage, registry, idle_ms) = argument
  actor.new_with_initialiser(1000, fn(self) {
    schedule_sweep(self, idle_ms)
    actor.initialised(DocumentState(
      self:,
      document: None,
      membership_reconciled: False,
      retirement_generation: 0,
      client_monitors: dict.new(),
    ))
    |> actor.selecting(
      process.new_selector()
      |> process.select(self)
      |> process.select_monitors(ClientDown),
    )
    |> actor.returning(self)
    |> Ok
  })
  |> actor.on_message(fn(state, message) {
    handle(topic, storage, registry, idle_ms, state, message)
  })
  |> actor.start
}

/// This document's in-memory state, rebuilding it from storage if it has none.
///
/// The returned value carries a fresh `last_touched_ms`. Every handler that
/// mutates the document reads it through here and writes the result back, so
/// that one line is what keeps the idle timer's clock current — no per-handler
/// bookkeeping. Read-only handlers do not write back, so a document nobody is
/// changing ages out even while it is being read; that is harmless, because
/// stopping is just a cache drop and this rebuilds it.
fn document(
  storage: store.Backend,
  topic: String,
  state: DocumentState,
) -> Result(Document, Nil) {
  recover_document(storage, topic, state) |> result.replace_error(Nil)
}

fn recover_document(
  storage: store.Backend,
  topic: String,
  state: DocumentState,
) -> Result(Document, git.PublicationError) {
  case state.document {
    Some(document) ->
      Ok(Document(..document, last_touched_ms: document_state.now_ms()))
    None -> {
      use recovery <- result.try(document_state.recover(storage, topic))
      list.each(recovery.warnings, log_summary_recovery(topic, _))
      let #(handle, sequence_number) = recovery.document.summary
      use stored_summary <- result.try(case store.get_summary(storage, topic) {
        Ok(summary) -> Ok(Some(summary))
        Error(store.NotFound) -> Ok(None)
        Error(store.Unavailable) -> Error(git.StorageUnavailable)
      })
      use Nil <- result.try(
        case
          handle != "" && stored_summary != Some(#(handle, sequence_number))
        {
          True ->
            store.put_summary(storage, topic, handle, sequence_number)
            |> result.replace_error(git.StorageUnavailable)
          False -> Ok(Nil)
        },
      )
      Ok(recovery.document)
    }
  }
}

fn summary_option(summary: #(String, Int)) -> Option(#(String, Int)) {
  case summary.0 {
    "" -> None
    _ -> Some(summary)
  }
}

@external(erlang, "floodgate_ffi", "log_summary_recovery")
fn log_summary_recovery(topic: String, reason: String) -> Nil

/// The `existing` flag every join-shaped reply carries: is this document already
/// known? Holding a cached `Document` is the in-memory half — the same test the old
/// single actor made against its document dictionary.
fn already_exists(
  storage: store.Backend,
  topic: String,
  state: DocumentState,
) -> Result(Bool, Nil) {
  case state.document {
    Some(_) -> Ok(True)
    None -> document_state.stored_document_exists(storage, topic)
  }
}

fn cache(
  state: DocumentState,
  document: Document,
) -> actor.Next(DocumentState, Message) {
  actor.continue(DocumentState(..state, document: Some(document)))
}

fn continue_or_retire(
  state: DocumentState,
) -> actor.Next(DocumentState, Message) {
  case state.document {
    None -> {
      // Finish requests already queued before retiring; never replay mutations.
      let generation = state.retirement_generation + 1
      process.send(state.self, RetireEmpty(generation))
      actor.continue(DocumentState(..state, retirement_generation: generation))
    }
    Some(_) -> actor.continue(state)
  }
}

fn read_or_reply(
  read: Result(value, Nil),
  reply: Subject(Result(response, Nil)),
  state: DocumentState,
  next: fn(value) -> actor.Next(DocumentState, Message),
) -> actor.Next(DocumentState, Message) {
  case read {
    Ok(value) -> next(value)
    Error(Nil) -> {
      process.send(reply, Error(Nil))
      continue_or_retire(state)
    }
  }
}

fn reconcile_membership(
  storage: store.Backend,
  topic: String,
  document: Document,
) -> Result(#(Document, List(#(Int, String))), Nil) {
  use ops <- result.try(store.get_ops(storage, topic))
  let unmatched =
    ops
    |> document_state.unmatched_clients
    |> list.filter(fn(client_id) { !dict.has_key(document.presence, client_id) })
  let #(reconciled, newest_first) =
    list.fold(unmatched, #(document, []), fn(acc, client_id) {
      let #(next, op) =
        sequence_leave(storage, topic, acc.0, client_id, now_seconds() * 1000)
      #(next, [op, ..acc.1])
    })
  Ok(#(reconciled, list.reverse(newest_first)))
}

fn sequence_leave(
  storage: store.Backend,
  topic: String,
  document: Document,
  client_id: String,
  timestamp: Int,
) -> #(Document, #(Int, String)) {
  let sequence_number = document.sequence_state.sequence_number + 1
  let left = sequencing.client_leave(document.sequence_state, client_id)
  let sequence_state =
    sequencing.SequenceState(..left, sequence_number: sequence_number)
  let data = json.string(client_id) |> json.to_string
  let message =
    system_message(
      "leave",
      data,
      sequence_number,
      sequence_state.minimum_sequence_number,
      timestamp,
    )
  persist_op(storage, topic, sequence_number, message)
  #(
    Document(
      ..document,
      sequence_state: sequence_state,
      history: document_state.remember(document, #(sequence_number, message)),
      presence: dict.delete(document.presence, client_id),
    ),
    #(sequence_number, message),
  )
}

fn forget_client(state: DocumentState, client_id: String) -> DocumentState {
  let monitors =
    dict.filter(state.client_monitors, fn(monitor, owner) {
      case owner.client_id == client_id {
        True -> {
          process.demonitor_process(monitor)
          False
        }
        False -> True
      }
    })
  DocumentState(..state, client_monitors: monitors)
}

fn monitor_client(
  state: DocumentState,
  client_id: String,
  owner: Option(ClientOwner),
) -> DocumentState {
  let state = forget_client(state, client_id)
  case owner {
    None -> state
    Some(owner) ->
      DocumentState(
        ..state,
        client_monitors: dict.insert(
          state.client_monitors,
          process.monitor(owner.pid),
          owner,
        ),
      )
  }
}

fn handle(
  topic: String,
  storage: store.Backend,
  registry: document_registry.Registry(Subject(Message)),
  idle_ms: Int,
  state: DocumentState,
  message: Message,
) -> actor.Next(DocumentState, Message) {
  case message {
    Dispatch(request, admitted) -> {
      process.send(admitted, Nil)
      handle(topic, storage, registry, idle_ms, state, request)
    }
    ClientDown(down) -> {
      let monitor = case down {
        process.ProcessDown(monitor:, ..) | process.PortDown(monitor:, ..) ->
          monitor
      }
      case dict.get(state.client_monitors, monitor) {
        Error(Nil) -> actor.continue(state)
        Ok(owner) -> {
          let state = forget_client(state, owner.client_id)
          owner.cleanup()
          case state.document {
            None -> continue_or_retire(state)
            Some(document) ->
              case dict.has_key(document.presence, owner.client_id) {
                False -> actor.continue(state)
                True -> {
                  let #(document, op) = case owner.mode {
                    Write -> {
                      let #(document, op) =
                        sequence_leave(
                          storage,
                          topic,
                          document,
                          owner.client_id,
                          now_seconds() * 1000,
                        )
                      #(document, Some(op))
                    }
                    Read -> #(
                      Document(
                        ..document,
                        presence: dict.delete(
                          document.presence,
                          owner.client_id,
                        ),
                      ),
                      None,
                    )
                  }
                  owner.departed(op)
                  cache(
                    state,
                    Document(
                      ..document,
                      last_touched_ms: document_state.now_ms(),
                    ),
                  )
                }
              }
          }
        }
      }
    }
    PublishedSummary(reply) -> {
      case recover_document(storage, topic, state) {
        Error(error) -> {
          process.send(reply, Error(error))
          continue_or_retire(state)
        }
        Ok(document) -> {
          case already_exists(storage, topic, state) {
            Error(Nil) -> {
              process.send(reply, Error(git.StorageUnavailable))
              continue_or_retire(state)
            }
            Ok(exists) -> {
              process.send(reply, Ok(summary_option(document.summary)))
              case exists {
                True -> cache(state, document)
                False -> continue_or_retire(state)
              }
            }
          }
        }
      }
    }
    WriteHeadRef(tenant, ref, sha, create, own_head, reply) -> {
      let outcome = case own_head {
        True -> RefReserved
        False ->
          case already_exists(storage, topic, state) {
            Error(Nil) -> RefUnavailable
            Ok(True) -> RefReserved
            Ok(False) -> write_generic_ref(storage, tenant, ref, sha, create)
          }
      }
      process.send(reply, outcome)
      continue_or_retire(state)
    }
    Create(topic, reply) -> {
      use existing <- read_or_reply(
        already_exists(storage, topic, state),
        reply,
        state,
      )
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      persist_document(storage, topic)
      process.send(reply, Ok(existing))
      cache(state, document)
    }
    CreateInitialized(topic, build, reply) -> {
      use existing <- read_or_reply(
        already_exists(storage, topic, state),
        reply,
        state,
      )
      case existing {
        True -> {
          process.send(reply, Ok(AlreadyExists))
          continue_or_retire(state)
        }
        False ->
          case build() {
            Error(initial_summary.StorageUnavailable) -> {
              process.send(reply, Error(Nil))
              continue_or_retire(state)
            }
            Error(initial_summary.InvalidSummary) -> {
              process.send(reply, Ok(InvalidInitialSummary))
              continue_or_retire(state)
            }
            Ok(summary) -> {
              persist_document(storage, topic)
              let #(sequence_state, summary_state) = case summary {
                Some(#(handle, sequence_number)) -> {
                  persist_summary(storage, topic, handle, sequence_number)
                  #(
                    sequencing.from_checkpoint(sequence_number, sequence_number),
                    #(handle, sequence_number),
                  )
                }
                None -> #(sequencing.new(), #("", 0))
              }
              process.send(reply, Ok(Created))
              cache(
                state,
                Document(
                  sequence_state: sequence_state,
                  history: [],
                  summary: summary_state,
                  presence: dict.new(),
                  last_touched_ms: document_state.now_ms(),
                ),
              )
            }
          }
      }
    }
    Connect(topic, client_id, mode, client, join_data, timestamp, owner, reply) -> {
      use existing <- read_or_reply(
        already_exists(storage, topic, state),
        reply,
        state,
      )
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      let reconciled = case state.membership_reconciled {
        True -> Ok(#(document, []))
        False -> reconcile_membership(storage, topic, document)
      }
      use #(document, recovery) <- read_or_reply(reconciled, reply, state)
      persist_document(storage, topic)
      let roster = dict.to_list(document.presence)
      let #(handle, summary_sequence_number) = document.summary
      case mode {
        Write -> {
          let sequence_number = document.sequence_state.sequence_number + 1
          let joined =
            sequencing.client_join(
              document.sequence_state,
              client_id,
              document.sequence_state.sequence_number,
            )
          let sequence_state =
            sequencing.SequenceState(..joined, sequence_number: sequence_number)
          let message =
            system_message(
              "join",
              join_data,
              sequence_number,
              sequence_state.minimum_sequence_number,
              timestamp,
            )
          persist_op(storage, topic, sequence_number, message)
          process.send(
            reply,
            Ok(Connected(
              existing,
              roster,
              document_state.initial_messages(
                document_state.remember(document, #(sequence_number, message)),
              ),
              handle,
              summary_sequence_number,
              sequence_number,
              recovery,
              Writer(sequence_number, message),
            )),
          )
          cache(
            monitor_client(
              DocumentState(..state, membership_reconciled: True),
              client_id,
              owner,
            ),
            Document(
              ..document,
              sequence_state: sequence_state,
              history: document_state.remember(document, #(
                sequence_number,
                message,
              )),
              presence: dict.insert(document.presence, client_id, client),
            ),
          )
        }
        Read -> {
          process.send(
            reply,
            Ok(Connected(
              existing,
              roster,
              document_state.initial_messages(document.history),
              handle,
              summary_sequence_number,
              document.sequence_state.sequence_number,
              recovery,
              Reader,
            )),
          )
          cache(
            monitor_client(
              DocumentState(..state, membership_reconciled: True),
              client_id,
              owner,
            ),
            Document(
              ..document,
              presence: dict.insert(document.presence, client_id, client),
            ),
          )
        }
      }
    }
    Join(topic, client_id, reply) -> {
      use existing <- read_or_reply(
        already_exists(storage, topic, state),
        reply,
        state,
      )
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      persist_document(storage, topic)
      process.send(reply, Ok(existing))
      cache(
        state,
        Document(
          ..document,
          sequence_state: sequencing.client_join(
            document.sequence_state,
            client_id,
            document.sequence_state.sequence_number,
          ),
          presence: dict.insert(
            document.presence,
            client_id,
            minimal_client(Write),
          ),
        ),
      )
    }
    JoinPresence(topic, client_id, mode, reply) -> {
      use existing <- read_or_reply(
        already_exists(storage, topic, state),
        reply,
        state,
      )
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      persist_document(storage, topic)
      process.send(reply, Ok(existing))
      cache(
        state,
        Document(
          ..document,
          presence: dict.insert(
            document.presence,
            client_id,
            minimal_client(mode),
          ),
        ),
      )
    }
    JoinSequenced(topic, client_id, data, timestamp, reply) -> {
      use existing <- read_or_reply(
        already_exists(storage, topic, state),
        reply,
        state,
      )
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      persist_document(storage, topic)
      let sequence_number = document.sequence_state.sequence_number + 1
      let joined =
        sequencing.client_join(
          document.sequence_state,
          client_id,
          document.sequence_state.sequence_number,
        )
      let sequence_state =
        sequencing.SequenceState(..joined, sequence_number: sequence_number)
      let message =
        system_message(
          "join",
          data,
          sequence_number,
          sequence_state.minimum_sequence_number,
          timestamp,
        )
      persist_op(storage, topic, sequence_number, message)
      process.send(
        reply,
        Ok(Joined(
          existing,
          sequence_number,
          sequence_state.minimum_sequence_number,
          message,
        )),
      )
      cache(
        state,
        Document(
          ..document,
          sequence_state: sequence_state,
          history: document_state.remember(document, #(sequence_number, message)),
          presence: dict.insert(
            document.presence,
            client_id,
            minimal_client(Write),
          ),
        ),
      )
    }
    Leave(_, client_id) -> {
      let state = forget_client(state, client_id)
      case state.document {
        None -> continue_or_retire(state)
        Some(document) ->
          cache(
            state,
            Document(
              ..document,
              sequence_state: sequencing.client_leave(
                document.sequence_state,
                client_id,
              ),
              presence: dict.delete(document.presence, client_id),
              last_touched_ms: document_state.now_ms(),
            ),
          )
      }
    }
    LeavePresence(_, client_id) -> {
      let state = forget_client(state, client_id)
      case state.document {
        None -> continue_or_retire(state)
        Some(document) ->
          cache(
            state,
            Document(
              ..document,
              presence: dict.delete(document.presence, client_id),
              last_touched_ms: document_state.now_ms(),
            ),
          )
      }
    }
    LeaveSequenced(topic, client_id, timestamp, reply) -> {
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      let #(document, #(sequence_number, message)) =
        sequence_leave(storage, topic, document, client_id, timestamp)
      process.send(
        reply,
        Ok(Left(
          sequence_number,
          document.sequence_state.minimum_sequence_number,
          message,
        )),
      )
      cache(forget_client(state, client_id), document)
    }
    Submit(
      topic,
      client_id,
      client_sequence_number,
      reference_sequence_number,
      contents,
      reply,
    ) -> {
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      case
        sequencing.assign_sequence_number(
          document.sequence_state,
          client_id,
          client_sequence_number,
          reference_sequence_number,
        )
      {
        Ok(sequencing.SequenceAssignment(
          sequence_state,
          sequence_number,
          minimum_sequence_number,
        )) -> {
          // Durable before acked, matching `SubmitMessage`. Replying first let
          // the caller wake and read storage before this write ran.
          persist_op(storage, topic, sequence_number, contents)
          process.send(
            reply,
            Ok(Assigned(sequence_number, minimum_sequence_number)),
          )
          cache(
            state,
            Document(
              ..document,
              sequence_state: sequence_state,
              history: document_state.remember(document, #(
                sequence_number,
                contents,
              )),
            ),
          )
        }
        Error(_) -> {
          process.send(
            reply,
            Ok(Rejected(document.sequence_state.sequence_number)),
          )
          actor.continue(state)
        }
      }
    }
    SubmitMessage(
      topic,
      client_id,
      client_sequence_number,
      reference_sequence_number,
      build,
      delivered,
      reply,
    ) -> {
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      case
        sequencing.assign_sequence_number(
          document.sequence_state,
          client_id,
          client_sequence_number,
          reference_sequence_number,
        )
      {
        Ok(sequencing.SequenceAssignment(
          sequence_state,
          sequence_number,
          minimum_sequence_number,
        )) -> {
          let message = build(sequence_number, minimum_sequence_number)
          persist_op(storage, topic, sequence_number, message)
          delivered([#(sequence_number, message)])
          process.send(
            reply,
            Ok(MessageAssigned(
              sequence_number,
              minimum_sequence_number,
              message,
            )),
          )
          cache(
            state,
            Document(
              ..document,
              sequence_state: sequence_state,
              history: document_state.remember(document, #(
                sequence_number,
                message,
              )),
            ),
          )
        }
        Error(_) -> {
          process.send(
            reply,
            Ok(MessageRejected(document.sequence_state.sequence_number)),
          )
          actor.continue(state)
        }
      }
    }
    SubmitSummary(
      topic,
      client_id,
      client_sequence_number,
      reference_sequence_number,
      contents,
      response_contents,
      handle,
      reply,
    ) -> {
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      case
        sequencing.assign_sequence_number(
          document.sequence_state,
          client_id,
          client_sequence_number,
          reference_sequence_number,
        )
      {
        Ok(sequencing.SequenceAssignment(
          sequence_state,
          summary_sequence_number,
          minimum_sequence_number,
        )) -> {
          let response_sequence_number = summary_sequence_number + 1
          let sequence_state =
            sequencing.SequenceState(
              ..sequence_state,
              sequence_number: response_sequence_number,
            )
          // Durable before acked, matching `SubmitSummaryMessages`. The write
          // order among these three is itself load-bearing — ops, then the
          // summary pointer — so the ack goes after all of them, not between.
          persist_op(storage, topic, summary_sequence_number, contents)
          persist_op(
            storage,
            topic,
            response_sequence_number,
            response_contents,
          )
          case handle {
            Some(handle) ->
              persist_summary(storage, topic, handle, summary_sequence_number)
            None -> Nil
          }
          process.send(
            reply,
            Ok(SummaryAssigned(
              summary_sequence_number,
              response_sequence_number,
              minimum_sequence_number,
            )),
          )
          cache(
            state,
            Document(
              ..document,
              sequence_state: sequence_state,
              history: document_state.remember_both(
                document,
                #(summary_sequence_number, contents),
                #(response_sequence_number, response_contents),
              ),
              summary: case handle {
                Some(handle) -> #(handle, summary_sequence_number)
                None -> document.summary
              },
            ),
          )
        }
        Error(_) -> {
          process.send(
            reply,
            Ok(SummaryRejected(document.sequence_state.sequence_number)),
          )
          actor.continue(state)
        }
      }
    }
    SubmitSummaryMessages(
      topic,
      client_id,
      client_sequence_number,
      reference_sequence_number,
      build,
      delivered,
      reply,
    ) -> {
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      case
        sequencing.assign_sequence_number(
          document.sequence_state,
          client_id,
          client_sequence_number,
          reference_sequence_number,
        )
      {
        Ok(sequencing.SequenceAssignment(
          sequence_state,
          summary_sequence_number,
          minimum_sequence_number,
        )) -> {
          let response_sequence_number = summary_sequence_number + 1
          let sequence_state =
            sequencing.SequenceState(
              ..sequence_state,
              sequence_number: response_sequence_number,
            )
          let #(summary_message, response_message, handle) =
            build(
              summary_sequence_number,
              response_sequence_number,
              minimum_sequence_number,
              dict.to_list(document.presence),
              document.summary,
            )
          persist_op(storage, topic, summary_sequence_number, summary_message)
          persist_op(storage, topic, response_sequence_number, response_message)
          case handle {
            Some(handle) ->
              persist_summary(storage, topic, handle, summary_sequence_number)
            None -> Nil
          }
          delivered([
            #(summary_sequence_number, summary_message),
            #(response_sequence_number, response_message),
          ])
          process.send(
            reply,
            Ok(SummaryMessagesAssigned(
              summary_sequence_number,
              response_sequence_number,
              minimum_sequence_number,
              summary_message,
              response_message,
            )),
          )
          cache(
            state,
            Document(
              ..document,
              sequence_state: sequence_state,
              history: document_state.remember_both(
                document,
                #(summary_sequence_number, summary_message),
                #(response_sequence_number, response_message),
              ),
              summary: case handle {
                Some(handle) -> #(handle, summary_sequence_number)
                None -> document.summary
              },
            ),
          )
        }
        Error(_) -> {
          process.send(
            reply,
            Ok(SummaryMessagesRejected(document.sequence_state.sequence_number)),
          )
          actor.continue(state)
        }
      }
    }
    Clients(_, reply) -> {
      process.send(reply, case state.document {
        None -> []
        Some(document) -> dict.keys(document.presence)
      })
      actor.continue(state)
    }
    Roster(_, reply) -> {
      process.send(reply, case state.document {
        None -> []
        Some(document) -> dict.to_list(document.presence)
      })
      actor.continue(state)
    }
    Exists(topic, reply) -> {
      process.send(reply, already_exists(storage, topic, state))
      actor.continue(state)
    }
    SequenceNumber(topic, reply) -> {
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      process.send(reply, Ok(document.sequence_state.sequence_number))
      actor.continue(state)
    }
    InitializeSummary(topic, handle, sequence_number, reply) -> {
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      persist_summary(storage, topic, handle, sequence_number)
      process.send(reply, Ok(Nil))
      cache(
        state,
        Document(
          ..document,
          sequence_state: sequencing.from_checkpoint(
            sequence_number,
            sequence_number,
          ),
          summary: #(handle, sequence_number),
        ),
      )
    }
    SetSummary(topic, handle, sequence_number, reply) -> {
      use document <- read_or_reply(
        document(storage, topic, state),
        reply,
        state,
      )
      persist_summary(storage, topic, handle, sequence_number)
      process.send(reply, Ok(Nil))
      cache(state, Document(..document, summary: #(handle, sequence_number)))
    }
    UpdateClientReferenceSequenceNumber(_, client_id, reference_sequence_number) -> {
      case state.document {
        None -> continue_or_retire(state)
        Some(document) ->
          case
            sequencing.update_client_rsn(
              document.sequence_state,
              client_id,
              reference_sequence_number,
            )
          {
            Error(_) -> actor.continue(state)
            Ok(sequence_state) ->
              cache(
                state,
                Document(
                  ..document,
                  sequence_state: sequence_state,
                  last_touched_ms: document_state.now_ms(),
                ),
              )
          }
      }
    }
    RetireEmpty(generation) ->
      case state.document, generation == state.retirement_generation {
        None, True -> {
          document_registry.delete(registry, topic)
          actor.stop()
        }
        _, _ -> actor.continue(state)
      }
    Sweep ->
      case state.document {
        None -> continue_or_retire(state)
        Some(_) ->
          case idle(state, idle_ms) {
            // Deregister *before* stopping, so the common path never leaves a row
            // pointing at a dead process. The owner's monitor is only the backstop
            // for the path this cannot cover — a crash.
            True -> {
              document_registry.delete(registry, topic)
              actor.stop()
            }
            False -> {
              schedule_sweep(state.self, idle_ms)
              actor.continue(state)
            }
          }
      }
  }
}

fn minimal_client(mode: Mode) -> String {
  json.object([#("mode", json.string(mode_to_string(mode)))])
  |> json.to_string
}

/// Durability before ack: every submit/join handler writes before it replies,
/// so a failed storage write must crash this supervised actor — a restart
/// rehydrates from what actually reached storage — rather than let an
/// unpersisted op be acked.
fn persist_op(
  storage: store.Backend,
  topic: String,
  sequence_number: Int,
  contents: String,
) -> Nil {
  let assert Ok(Nil) = store.put_op(storage, topic, sequence_number, contents)
  Nil
}

/// See `persist_op`.
fn persist_document(storage: store.Backend, topic: String) -> Nil {
  let assert Ok(Nil) = store.put_document(storage, topic)
  Nil
}

/// See `persist_op`. The pointer is the only stored record of the published
/// head; `refs/heads/<document>` is derived from it on read (ADR-011).
fn persist_summary(
  storage: store.Backend,
  topic: String,
  handle: String,
  sequence_number: Int,
) -> Nil {
  let assert Ok(Nil) =
    store.put_summary(storage, topic, handle, sequence_number)
  Nil
}

pub fn stored_message_to_json(op: #(Int, String)) -> json.Json {
  case
    json.parse(op.1, decode.field("sequenceNumber", decode.int, decode.success))
  {
    Ok(_) -> raw_json(op.1)
    Error(_) ->
      json.object([
        #("sequenceNumber", json.int(op.0)),
        #("contents", json.string(op.1)),
      ])
  }
}

fn system_message(
  kind: String,
  data: String,
  sequence_number: Int,
  minimum_sequence_number: Int,
  timestamp: Int,
) -> String {
  json.object([
    #("clientId", json.null()),
    #("sequenceNumber", json.int(sequence_number)),
    #("minimumSequenceNumber", json.int(minimum_sequence_number)),
    #("clientSequenceNumber", json.int(-1)),
    #("referenceSequenceNumber", json.int(-1)),
    #("type", json.string(kind)),
    #("contents", json.null()),
    #("data", json.string(data)),
    #("timestamp", json.int(timestamp)),
  ])
  |> json.to_string
}

@external(erlang, "floodgate_ffi", "raw_json")
fn raw_json(value: String) -> json.Json

@external(erlang, "floodgate_ffi", "getenv")
fn getenv(name: String, default: String) -> String

fn now_seconds() -> Int {
  timestamp.system_time()
  |> timestamp.to_unix_seconds_and_nanoseconds
  |> fn(value) { value.0 }
}
