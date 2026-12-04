//// Floodgate document detail with metadata, deltas, summaries, refs, and git objects.

import floodgate_admin/router
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event

import floodgate_admin/api

@external(javascript, "../../floodgate_admin_ffi.mjs", "focus_element")
fn focus_element(id: String) -> Nil

/// Number of operations fetched per Op Stream page (initial load, Load More,
/// and jump-to-sequence all use this window).
pub const page_size = 100

// ─────────────────────────────────────────────────────────────────────────────
// Model
// ─────────────────────────────────────────────────────────────────────────────

pub type Tab {
  MetadataTab
  OperationStreamTab
  SummariesTab
  ReferencesTab
  GitTab
}

pub type GitView {
  GitNone
  GitBlobView(sha: String, blob: Option(api.GitBlob))
  GitTreeView(sha: String, tree: Option(api.GitTree))
  GitCommitView(sha: String, commit: Option(api.GitCommit))
}

pub type PageState {
  Loading
  Loaded
  NotFound
  LoadFailed(String)
}

pub type Model {
  Model(
    tenant_id: String,
    document_id: String,
    state: PageState,
    active_tab: Tab,
    // Metadata
    document: Option(api.DocumentItem),
    session: Option(api.SessionInfo),
    // Deltas
    deltas: List(api.DeltaItem),
    deltas_loading: Bool,
    deltas_from: Int,
    deltas_has_more: Bool,
    deltas_error: Option(String),
    // Jump-to-sequence input, and the sequence a jump last targeted (for the
    // "no operations at or after N" empty message).
    sequence_input: String,
    jump_target: Option(Int),
    // Summaries
    summaries: List(api.SummaryItem),
    summaries_loading: Bool,
    summaries_error: Option(String),
    // Refs
    references: List(api.ReferenceItem),
    references_loading: Bool,
    references_error: Option(String),
    // Git objects
    git_view: GitView,
    git_loading: Bool,
    git_error: Option(String),
  )
}

pub fn init(tenant_id: String, document_id: String) -> Model {
  Model(
    tenant_id: tenant_id,
    document_id: document_id,
    state: Loading,
    // The operation stream is the primary incident-investigation surface.
    active_tab: OperationStreamTab,
    document: None,
    session: None,
    deltas: [],
    deltas_loading: True,
    deltas_from: -1,
    deltas_has_more: False,
    deltas_error: None,
    sequence_input: "",
    jump_target: None,
    summaries: [],
    summaries_loading: True,
    summaries_error: None,
    references: [],
    references_loading: True,
    references_error: None,
    git_view: GitNone,
    git_loading: False,
    git_error: None,
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// Messages
// ─────────────────────────────────────────────────────────────────────────────

pub type Message {
  // Tab navigation
  SwitchTab(Tab)
  TabKeyNavigation(String)
  // Data loaded
  DocumentLoaded(api.DocumentDetailResponse)
  DocumentLoadError(String)
  DocumentNotFound
  DeltasLoaded(List(api.DeltaItem))
  DeltasLoadError(String)
  SummariesLoaded(List(api.SummaryItem))
  SummariesLoadError(String)
  ReferencesLoaded(List(api.ReferenceItem))
  ReferencesLoadError(String)
  // Deltas pagination and direct sequence access
  LoadMoreDeltas
  UpdateSequenceInput(String)
  JumpToSequence
  ReloadOperationsFromStart
  // Git object navigation
  ViewBlob(String)
  ViewTree(String)
  ViewCommit(String)
  BlobLoaded(api.GitBlob)
  TreeLoaded(api.GitTree)
  CommitLoaded(api.GitCommit)
  GitLoadError(String)
}

/// Fixed tab order for the tablist, driving roving focus and arrow-key
/// navigation. The operation stream leads because it is the primary surface.
pub fn all_tabs() -> List(Tab) {
  [OperationStreamTab, MetadataTab, SummariesTab, ReferencesTab, GitTab]
}

fn tab_id(tab: Tab) -> String {
  case tab {
    MetadataTab -> "metadata"
    OperationStreamTab -> "opstream"
    SummariesTab -> "summaries"
    ReferencesTab -> "refs"
    GitTab -> "git"
  }
}

fn tab_label(tab: Tab) -> String {
  case tab {
    MetadataTab -> "Metadata"
    OperationStreamTab -> "Op Stream"
    SummariesTab -> "Summaries"
    ReferencesTab -> "Refs"
    GitTab -> "Git Objects"
  }
}

fn is_tab_navigation_key(key: String) -> Bool {
  case key {
    "ArrowRight" | "ArrowLeft" | "ArrowUp" | "ArrowDown" | "Home" | "End" ->
      True
    _ -> False
  }
}

/// The tab a keyboard navigation key selects from the current one, wrapping at
/// both ends. Non-navigation keys leave the selection unchanged.
pub fn tab_step(current: Tab, key: String) -> Tab {
  let tabs = all_tabs()
  case key {
    "ArrowRight" | "ArrowDown" -> neighbour(tabs, current, 1)
    "ArrowLeft" | "ArrowUp" -> neighbour(tabs, current, -1)
    "Home" -> result.unwrap(list.first(tabs), current)
    "End" -> result.unwrap(list.last(tabs), current)
    _ -> current
  }
}

fn neighbour(tabs: List(Tab), current: Tab, delta: Int) -> Tab {
  let count = list.length(tabs)
  let index =
    index_of(tabs, current)
    |> result.unwrap(0)
  let next = { index + delta + count } % count
  tabs
  |> list.drop(next)
  |> list.first
  |> result.unwrap(current)
}

fn index_of(tabs: List(Tab), target: Tab) -> Result(Int, Nil) {
  tabs
  |> list.index_map(fn(tab, index) { #(tab, index) })
  |> list.find(fn(pair) { pair.0 == target })
  |> result.map(fn(pair) { pair.1 })
}

/// The `from` value that returns operations starting at `target` inclusive.
///
/// The backend deltas query is exclusive — it returns operations whose
/// sequence number is strictly greater than `from` — so viewing from `target`
/// asks for `target - 1`. Sequence 0 (or any lower request) maps to -1, the
/// whole-stream sentinel.
pub fn sequence_to_from(target: Int) -> Int {
  int.max(target - 1, -1)
}

// ─────────────────────────────────────────────────────────────────────────────
// Update
// ─────────────────────────────────────────────────────────────────────────────

pub fn update(model: Model, message: Message) -> #(Model, Effect(Message)) {
  case message {
    SwitchTab(tab) -> #(Model(..model, active_tab: tab), effect.none())

    TabKeyNavigation(key) ->
      case is_tab_navigation_key(key) {
        False -> #(model, effect.none())
        True -> {
          let next = tab_step(model.active_tab, key)
          #(Model(..model, active_tab: next), focus_tab_effect(next))
        }
      }

    DocumentLoaded(response) -> #(
      Model(
        ..model,
        state: Loaded,
        document: Some(response.document),
        session: response.session,
      ),
      effect.none(),
    )

    DocumentNotFound -> #(Model(..model, state: NotFound), effect.none())

    DocumentLoadError(error) -> #(
      Model(..model, state: LoadFailed(error)),
      effect.none(),
    )

    DeltasLoaded(deltas) -> {
      let new_from =
        list.last(deltas)
        |> result.map(fn(delta) { delta.sequence_number })
        |> result.unwrap(model.deltas_from)
      #(
        Model(
          ..model,
          deltas: list.append(model.deltas, deltas),
          deltas_loading: False,
          deltas_from: new_from,
          deltas_has_more: list.length(deltas) >= page_size,
          deltas_error: None,
        ),
        effect.none(),
      )
    }

    DeltasLoadError(error) -> #(
      Model(..model, deltas_loading: False, deltas_error: Some(error)),
      effect.none(),
    )

    SummariesLoaded(summaries) -> #(
      Model(
        ..model,
        summaries: summaries,
        summaries_loading: False,
        summaries_error: None,
      ),
      effect.none(),
    )

    SummariesLoadError(error) -> #(
      Model(..model, summaries_loading: False, summaries_error: Some(error)),
      effect.none(),
    )

    ReferencesLoaded(references) -> #(
      Model(
        ..model,
        references: references,
        references_loading: False,
        references_error: None,
      ),
      effect.none(),
    )

    ReferencesLoadError(error) -> #(
      Model(..model, references_loading: False, references_error: Some(error)),
      effect.none(),
    )

    LoadMoreDeltas ->
      case model.deltas_loading {
        True -> #(model, effect.none())
        False -> #(
          Model(..model, deltas_loading: True, deltas_error: None),
          effect.none(),
        )
      }

    UpdateSequenceInput(value) -> #(
      Model(..model, sequence_input: value),
      effect.none(),
    )

    JumpToSequence ->
      case model.deltas_loading {
        True -> #(model, effect.none())
        False ->
          case parse_sequence(model.sequence_input) {
            Ok(target) -> #(
              Model(
                ..model,
                deltas: [],
                deltas_from: sequence_to_from(target),
                deltas_loading: True,
                deltas_has_more: False,
                deltas_error: None,
                jump_target: Some(target),
              ),
              effect.none(),
            )
            Error(Nil) -> #(
              Model(
                ..model,
                deltas_error: Some(
                  "Enter a whole sequence number (0 or higher).",
                ),
              ),
              effect.none(),
            )
          }
      }

    ReloadOperationsFromStart ->
      case model.deltas_loading {
        True -> #(model, effect.none())
        False -> #(
          Model(
            ..model,
            deltas: [],
            deltas_from: -1,
            deltas_loading: True,
            deltas_has_more: False,
            deltas_error: None,
            jump_target: None,
            sequence_input: "",
          ),
          effect.none(),
        )
      }

    ViewBlob(sha) ->
      case model.git_loading {
        True -> #(Model(..model, active_tab: GitTab), effect.none())
        False -> #(
          Model(
            ..model,
            active_tab: GitTab,
            git_view: GitBlobView(sha, None),
            git_loading: True,
            git_error: None,
          ),
          effect.none(),
        )
      }

    ViewTree(sha) ->
      case model.git_loading {
        True -> #(Model(..model, active_tab: GitTab), effect.none())
        False -> #(
          Model(
            ..model,
            active_tab: GitTab,
            git_view: GitTreeView(sha, None),
            git_loading: True,
            git_error: None,
          ),
          effect.none(),
        )
      }

    ViewCommit(sha) ->
      case model.git_loading {
        True -> #(Model(..model, active_tab: GitTab), effect.none())
        False -> #(
          Model(
            ..model,
            active_tab: GitTab,
            git_view: GitCommitView(sha, None),
            git_loading: True,
            git_error: None,
          ),
          effect.none(),
        )
      }

    BlobLoaded(blob) ->
      case model.git_view {
        GitBlobView(sha, None) if sha == blob.sha -> #(
          Model(
            ..model,
            git_view: GitBlobView(blob.sha, Some(blob)),
            git_loading: False,
          ),
          effect.none(),
        )
        GitNone | GitBlobView(_, _) | GitTreeView(_, _) | GitCommitView(_, _) -> #(
          model,
          effect.none(),
        )
      }

    TreeLoaded(tree) ->
      case model.git_view {
        GitTreeView(sha, None) if sha == tree.sha -> #(
          Model(
            ..model,
            git_view: GitTreeView(tree.sha, Some(tree)),
            git_loading: False,
          ),
          effect.none(),
        )
        GitNone | GitBlobView(_, _) | GitTreeView(_, _) | GitCommitView(_, _) -> #(
          model,
          effect.none(),
        )
      }

    CommitLoaded(commit) ->
      case model.git_view {
        GitCommitView(sha, None) if sha == commit.sha -> #(
          Model(
            ..model,
            git_view: GitCommitView(commit.sha, Some(commit)),
            git_loading: False,
          ),
          effect.none(),
        )
        GitNone | GitBlobView(_, _) | GitTreeView(_, _) | GitCommitView(_, _) -> #(
          model,
          effect.none(),
        )
      }

    GitLoadError(error) -> #(
      Model(..model, git_loading: False, git_error: Some(error)),
      effect.none(),
    )
  }
}

/// Parse the jump-to-sequence input: a non-negative whole number.
fn parse_sequence(raw: String) -> Result(Int, Nil) {
  case int.parse(string.trim(raw)) {
    Ok(number) if number >= 0 -> Ok(number)
    Ok(_) | Error(_) -> Error(Nil)
  }
}

fn focus_tab_effect(tab: Tab) -> Effect(Message) {
  effect.from(fn(_dispatch) { focus_element("tab-" <> tab_id(tab)) })
}

// ─────────────────────────────────────────────────────────────────────────────
// View
// ─────────────────────────────────────────────────────────────────────────────

pub fn view(model: Model) -> Element(Message) {
  html.div([attribute.class("page document-detail-page")], [
    html.div([attribute.class("page-header")], [
      html.div([], [
        html.a(
          [
            attribute.class("back-link"),
            attribute.href(router.to_path(router.DocumentList(model.tenant_id))),
          ],
          [html.text("Back to Documents")],
        ),
        html.div([attribute.class("page-title-row")], [
          html.h1([attribute.class("page-title")], [
            html.text("Document: " <> model.document_id),
          ]),
        ]),
      ]),
    ]),
    view_page_content(model),
  ])
}

fn view_page_content(model: Model) -> Element(Message) {
  case model.state {
    Loading ->
      html.div([attribute.class("loading-state"), attribute.role("status")], [
        html.p([], [html.text("Loading document...")]),
      ])

    NotFound ->
      html.div([attribute.class("empty-state card")], [
        html.p([], [html.text("Document not found.")]),
      ])

    LoadFailed(message) ->
      html.div([attribute.class("error-state")], [
        html.div(
          [attribute.class("alert alert-error"), attribute.role("alert")],
          [
            html.span(
              [attribute.class("alert-icon"), attribute.aria_hidden(True)],
              [html.text("!")],
            ),
            html.span([attribute.class("alert-message")], [html.text(message)]),
          ],
        ),
      ])

    Loaded ->
      html.div([attribute.class("document-detail-content")], [
        view_tabs(model),
        view_tab_content(model),
      ])
  }
}

fn view_tabs(model: Model) -> Element(Message) {
  html.div(
    [
      attribute.class("tab-bar"),
      attribute.role("tablist"),
      attribute.aria_label("Document views"),
      // Conditionally prevents default only for arrow/Home/End so Tab is never
      // trapped; Lustre's plain on_keydown can't express that.
      event.advanced("keydown", tab_keydown_handler()),
    ],
    list.map(all_tabs(), fn(tab) { tab_button(tab, model.active_tab) }),
  )
}

fn tab_keydown_handler() -> decode.Decoder(event.Handler(Message)) {
  use key <- decode.field("key", decode.string)
  decode.success(event.handler(
    dispatch: TabKeyNavigation(key),
    prevent_default: is_tab_navigation_key(key),
    stop_propagation: False,
  ))
}

fn tab_button(tab: Tab, active: Tab) -> Element(Message) {
  let is_active = tab == active
  html.button(
    [
      attribute.class(case is_active {
        True -> "tab-btn tab-btn-active"
        False -> "tab-btn"
      }),
      attribute.id("tab-" <> tab_id(tab)),
      attribute.role("tab"),
      attribute.aria_selected(is_active),
      attribute.aria_controls("panel-" <> tab_id(tab)),
      // Roving tabindex: only the active tab is in the tab sequence.
      attribute.tabindex(case is_active {
        True -> 0
        False -> -1
      }),
      event.on_click(SwitchTab(tab)),
    ],
    [html.text(tab_label(tab))],
  )
}

fn view_tab_content(model: Model) -> Element(Message) {
  let tab = model.active_tab
  html.div(
    [
      attribute.class("tab-panel"),
      attribute.id("panel-" <> tab_id(tab)),
      attribute.role("tabpanel"),
      attribute.aria_labelledby("tab-" <> tab_id(tab)),
      attribute.tabindex(0),
    ],
    [
      case tab {
        MetadataTab -> view_metadata(model)
        OperationStreamTab -> view_operation_stream(model)
        SummariesTab -> view_summaries(model)
        ReferencesTab -> view_references(model)
        GitTab -> view_git(model)
      },
    ],
  )
}

// --- Metadata tab ---

fn view_metadata(model: Model) -> Element(Message) {
  case model.document {
    None -> html.div([], [])
    Some(document) ->
      html.div([attribute.class("card")], [
        html.h2([], [html.text("Document Info")]),
        html.div([attribute.class("detail-row")], [
          html.span([attribute.class("detail-label")], [html.text("ID")]),
          html.span([attribute.class("detail-value mono")], [
            html.text(document.id),
          ]),
        ]),
        html.div([attribute.class("detail-row")], [
          html.span([attribute.class("detail-label")], [html.text("Tenant")]),
          html.span([attribute.class("detail-value mono")], [
            html.text(document.tenant_id),
          ]),
        ]),
        html.div([attribute.class("detail-row")], [
          html.span([attribute.class("detail-label")], [
            html.text("Sequence number"),
          ]),
          html.span([attribute.class("detail-value")], [
            html.text(int.to_string(document.sequence_number)),
          ]),
        ]),
        html.div([attribute.class("detail-row")], [
          html.span([attribute.class("detail-label")], [html.text("Session")]),
          html.span([attribute.class("detail-value")], [
            html.span(
              [
                attribute.class(case document.session_alive {
                  True -> "status-dot status-active"
                  False -> "status-dot status-inactive"
                }),
              ],
              [],
            ),
            html.text(case document.session_alive {
              True -> " Active"
              False -> " Inactive"
            }),
          ]),
        ]),
        view_session_info(model.session),
      ])
  }
}

fn view_session_info(session: Option(api.SessionInfo)) -> Element(Message) {
  case session {
    None -> html.div([], [])
    Some(session) ->
      html.div([attribute.class("session-info")], [
        html.h2([], [html.text("Live Session")]),
        html.div([attribute.class("detail-row")], [
          html.span([attribute.class("detail-label")], [
            html.text("Current sequence"),
          ]),
          html.span([attribute.class("detail-value")], [
            html.text(int.to_string(session.current_sequence_number)),
          ]),
        ]),
        html.div([attribute.class("detail-row")], [
          html.span([attribute.class("detail-label")], [
            html.text("Minimum sequence"),
          ]),
          html.span([attribute.class("detail-value")], [
            html.text(int.to_string(session.current_minimum_sequence_number)),
          ]),
        ]),
        html.div([attribute.class("detail-row")], [
          html.span([attribute.class("detail-label")], [html.text("Clients")]),
          html.span([attribute.class("detail-value")], [
            html.text(int.to_string(session.client_count)),
          ]),
        ]),
        html.div([attribute.class("detail-row")], [
          html.span([attribute.class("detail-label")], [html.text("History")]),
          html.span([attribute.class("detail-value")], [
            html.text(int.to_string(session.history_size) <> " ops"),
          ]),
        ]),
      ])
  }
}

// --- Op Stream tab ---

fn view_operation_stream(model: Model) -> Element(Message) {
  html.div([attribute.class("card")], [
    html.h2([], [html.text("Op Stream")]),
    view_operation_toolbar(model),
    view_operation_error(model.deltas_error),
    case model.deltas {
      [] ->
        case model.deltas_loading {
          True ->
            html.p([attribute.role("status")], [
              html.text("Loading operations..."),
            ])
          False -> view_operation_empty(model)
        }
      deltas ->
        html.div([], [
          html.div(
            [attribute.class("op-stream")],
            list.map(deltas, fn(delta) { view_operation_entry(delta) }),
          ),
          case model.deltas_has_more {
            True ->
              html.div([attribute.class("load-more")], [
                case model.deltas_loading {
                  True ->
                    html.p([attribute.role("status")], [
                      html.text("Loading more operations..."),
                    ])
                  False ->
                    html.button(
                      [
                        attribute.class("btn btn-secondary"),
                        event.on_click(LoadMoreDeltas),
                      ],
                      [html.text("Load More")],
                    )
                },
              ])
            False -> element.none()
          },
        ])
    },
    view_operation_legend(),
  ])
}

fn view_operation_toolbar(model: Model) -> Element(Message) {
  html.div([attribute.class("op-toolbar")], [
    html.form([event.on_submit(fn(_) { JumpToSequence })], [
      html.div([attribute.class("control")], [
        html.label([attribute.for("seq-jump")], [html.text("Jump to sequence")]),
        html.input([
          attribute.id("seq-jump"),
          attribute.class("seq-input"),
          attribute.type_("number"),
          attribute.min("0"),
          attribute.value(model.sequence_input),
          attribute.placeholder("e.g. 5000"),
          event.on_input(UpdateSequenceInput),
        ]),
      ]),
      html.button(
        [attribute.type_("submit"), attribute.class("btn btn-secondary")],
        [
          html.text("Go"),
        ],
      ),
    ]),
    case model.jump_target {
      Some(_) ->
        html.button(
          [
            attribute.class("btn btn-secondary"),
            event.on_click(ReloadOperationsFromStart),
          ],
          [html.text("From start")],
        )
      None -> element.none()
    },
  ])
}

fn view_operation_empty(model: Model) -> Element(Message) {
  case model.jump_target {
    Some(target) ->
      html.p([attribute.class("text-muted")], [
        html.text(
          "No operations at or after sequence "
          <> int.to_string(target)
          <> ". Try a lower number or start from the beginning.",
        ),
      ])
    None ->
      html.p([attribute.class("text-muted")], [
        html.text(
          "No operations recorded yet. Operations appear here as clients edit this document.",
        ),
      ])
  }
}

fn view_operation_error(error: Option(String)) -> Element(Message) {
  case error {
    None -> element.none()
    Some(message) ->
      html.div([attribute.class("alert alert-error"), attribute.role("alert")], [
        html.span([attribute.class("alert-icon"), attribute.aria_hidden(True)], [
          html.text("!"),
        ]),
        html.span([attribute.class("alert-message")], [html.text(message)]),
      ])
  }
}

fn view_operation_legend() -> Element(Message) {
  html.p([attribute.class("op-legend")], [
    html.dfn([], [html.text("Ref seq")]),
    html.text(
      " — the sequence number a client had processed when it created the op. ",
    ),
    html.dfn([], [html.text("Min seq")]),
    html.text(
      " — the lowest sequence number still inside the collaboration window.",
    ),
  ])
}

/// A git object that failed to load: prefer the specific recovery message when
/// one was captured, otherwise the tab's own hint.
fn view_git_load_error(model: Model, fallback: String) -> Element(Message) {
  html.p([attribute.role("alert")], [
    html.text(option.unwrap(model.git_error, fallback)),
  ])
}

fn view_operation_entry(delta: api.DeltaItem) -> Element(Message) {
  let type_class = "op-type op-type-" <> delta.type_
  html.div([attribute.class("op-entry")], [
    html.div([attribute.class("op-header")], [
      html.span([attribute.class("op-sn mono")], [
        html.text("#" <> int.to_string(delta.sequence_number)),
      ]),
      html.span([attribute.class(type_class)], [html.text(delta.type_)]),
      html.span([attribute.class("op-client mono")], [
        html.text(option.unwrap(delta.client_id, "system")),
      ]),
      html.span([attribute.class("op-meta text-muted")], [
        html.text(
          "ref seq "
          <> int.to_string(delta.reference_sequence_number)
          <> " · min seq "
          <> int.to_string(delta.minimum_sequence_number),
        ),
      ]),
    ]),
    case delta.contents {
      "" -> element.none()
      contents ->
        html.div([attribute.class("op-contents")], [
          html.pre([], [html.code([], [html.text(contents)])]),
        ])
    },
  ])
}

// --- Summaries tab ---

fn view_summaries(model: Model) -> Element(Message) {
  html.div([attribute.class("card")], [
    html.h2([], [html.text("Summaries")]),
    case model.summaries {
      [] ->
        case model.summaries_error, model.summaries_loading {
          Some(message), True | Some(message), False ->
            view_operation_error(Some(message))
          None, True ->
            html.p([attribute.role("status")], [
              html.text("Loading summaries..."),
            ])
          None, False ->
            html.p([attribute.class("text-muted")], [
              html.text(
                "No summaries yet. Summaries appear once the document is snapshotted.",
              ),
            ])
        }
      summaries ->
        html.table([attribute.class("data-table")], [
          html.thead([], [
            html.tr([], [
              html.th([], [html.text("Handle")]),
              html.th([], [html.text("SN")]),
              html.th([], [html.text("Tree SHA")]),
              html.th([], [html.text("Commit SHA")]),
              html.th([], [html.text("Parent")]),
            ]),
          ]),
          html.tbody(
            [],
            list.map(summaries, fn(summary) {
              html.tr([], [
                html.td([attribute.class("mono")], [html.text(summary.handle)]),
                html.td([], [html.text(int.to_string(summary.sequence_number))]),
                html.td([], [view_sha_link_tree(summary.tree_sha)]),
                html.td([], [view_sha_link_commit(summary.commit_sha)]),
                html.td([attribute.class("mono")], [
                  html.text(option.unwrap(summary.parent_handle, "-")),
                ]),
              ])
            }),
          ),
        ])
    },
  ])
}

fn view_sha_link_tree(sha: Option(String)) -> Element(Message) {
  case sha {
    None -> html.text("-")
    Some(hash) ->
      html.button(
        [
          attribute.class("sha-link sha-button mono"),
          event.on_click(ViewTree(hash)),
        ],
        [
          html.text(short_sha(hash)),
        ],
      )
  }
}

fn view_sha_link_commit(sha: Option(String)) -> Element(Message) {
  case sha {
    None -> html.text("-")
    Some(hash) ->
      html.button(
        [
          attribute.class("sha-link sha-button mono"),
          event.on_click(ViewCommit(hash)),
        ],
        [
          html.text(short_sha(hash)),
        ],
      )
  }
}

fn short_sha(sha: String) -> String {
  case sha {
    "" -> "-"
    _ -> string.slice(sha, 0, 12)
  }
}

// --- Refs tab ---

fn view_references(model: Model) -> Element(Message) {
  html.div([attribute.class("card")], [
    html.h2([], [html.text("Refs")]),
    case model.references {
      [] ->
        case model.references_error, model.references_loading {
          Some(message), True | Some(message), False ->
            view_operation_error(Some(message))
          None, True ->
            html.p([attribute.role("status")], [html.text("Loading refs...")])
          None, False ->
            html.p([attribute.class("text-muted")], [
              html.text(
                "No refs yet. Refs point to the latest summary once one exists.",
              ),
            ])
        }
      references ->
        html.table([attribute.class("data-table")], [
          html.thead([], [
            html.tr([], [
              html.th([], [html.text("Ref Path")]),
              html.th([], [html.text("SHA")]),
            ]),
          ]),
          html.tbody(
            [],
            list.map(references, fn(reference) {
              html.tr([], [
                html.td([attribute.class("mono")], [
                  html.text(reference.reference),
                ]),
                html.td([], [
                  html.button(
                    [
                      attribute.class("sha-link sha-button mono"),
                      event.on_click(ViewCommit(reference.sha)),
                    ],
                    [html.text(short_sha(reference.sha))],
                  ),
                ]),
              ])
            }),
          ),
        ])
    },
  ])
}

// --- Git objects tab ---

fn view_git(model: Model) -> Element(Message) {
  html.div([attribute.class("card")], [
    html.h2([], [html.text("Git Objects")]),
    case model.git_view {
      GitNone ->
        html.p([attribute.class("text-muted")], [
          html.text(
            "Click a SHA link in Summaries or Refs to view git objects.",
          ),
        ])

      GitBlobView(sha, blob) ->
        html.div([], [
          view_git_breadcrumb("blob", sha),
          case blob {
            None ->
              case model.git_loading {
                True ->
                  html.p([attribute.role("status")], [
                    html.text("Loading blob..."),
                  ])
                False ->
                  view_git_load_error(
                    model,
                    "Couldn't load this blob. Try the link again.",
                  )
              }
            Some(blob) ->
              html.div([attribute.class("git-object")], [
                html.div([attribute.class("detail-row")], [
                  html.span([attribute.class("detail-label")], [
                    html.text("SHA"),
                  ]),
                  html.span([attribute.class("detail-value mono")], [
                    html.text(blob.sha),
                  ]),
                ]),
                html.div([attribute.class("detail-row")], [
                  html.span([attribute.class("detail-label")], [
                    html.text("Size"),
                  ]),
                  html.span([attribute.class("detail-value")], [
                    html.text(int.to_string(blob.size) <> " bytes"),
                  ]),
                ]),
                html.div([attribute.class("git-content")], [
                  html.pre([], [html.code([], [html.text(blob.content)])]),
                ]),
              ])
          },
        ])

      GitTreeView(sha, tree) ->
        html.div([], [
          view_git_breadcrumb("tree", sha),
          case tree {
            None ->
              case model.git_loading {
                True ->
                  html.p([attribute.role("status")], [
                    html.text("Loading tree..."),
                  ])
                False ->
                  view_git_load_error(
                    model,
                    "Couldn't load this tree. Try the link again.",
                  )
              }
            Some(tree) ->
              html.div([attribute.class("git-object")], [
                html.div([attribute.class("detail-row")], [
                  html.span([attribute.class("detail-label")], [
                    html.text("SHA"),
                  ]),
                  html.span([attribute.class("detail-value mono")], [
                    html.text(tree.sha),
                  ]),
                ]),
                html.table([attribute.class("data-table")], [
                  html.thead([], [
                    html.tr([], [
                      html.th([], [html.text("Mode")]),
                      html.th([], [html.text("Type")]),
                      html.th([], [html.text("SHA")]),
                      html.th([], [html.text("Path")]),
                    ]),
                  ]),
                  html.tbody(
                    [],
                    list.map(tree.tree, fn(entry) {
                      html.tr([], [
                        html.td([attribute.class("mono")], [
                          html.text(entry.mode),
                        ]),
                        html.td([], [html.text(entry.entry_type)]),
                        html.td([], [
                          case entry.entry_type {
                            "tree" ->
                              html.button(
                                [
                                  attribute.class("sha-link sha-button mono"),
                                  event.on_click(ViewTree(entry.sha)),
                                ],
                                [html.text(short_sha(entry.sha))],
                              )
                            "blob" ->
                              html.button(
                                [
                                  attribute.class("sha-link sha-button mono"),
                                  event.on_click(ViewBlob(entry.sha)),
                                ],
                                [html.text(short_sha(entry.sha))],
                              )
                            _ ->
                              html.span([attribute.class("mono")], [
                                html.text(short_sha(entry.sha)),
                              ])
                          },
                        ]),
                        html.td([], [html.text(entry.path)]),
                      ])
                    }),
                  ),
                ]),
              ])
          },
        ])

      GitCommitView(sha, commit) ->
        html.div([], [
          view_git_breadcrumb("commit", sha),
          case commit {
            None ->
              case model.git_loading {
                True ->
                  html.p([attribute.role("status")], [
                    html.text("Loading commit..."),
                  ])
                False ->
                  view_git_load_error(
                    model,
                    "Couldn't load this commit. Try the link again.",
                  )
              }
            Some(commit) ->
              html.div([attribute.class("git-object")], [
                html.div([attribute.class("detail-row")], [
                  html.span([attribute.class("detail-label")], [
                    html.text("SHA"),
                  ]),
                  html.span([attribute.class("detail-value mono")], [
                    html.text(commit.sha),
                  ]),
                ]),
                html.div([attribute.class("detail-row")], [
                  html.span([attribute.class("detail-label")], [
                    html.text("Tree"),
                  ]),
                  html.button(
                    [
                      attribute.class("sha-link sha-button mono"),
                      event.on_click(ViewTree(commit.tree)),
                    ],
                    [html.text(short_sha(commit.tree))],
                  ),
                ]),
                html.div([attribute.class("detail-row")], [
                  html.span([attribute.class("detail-label")], [
                    html.text("Parents"),
                  ]),
                  html.span(
                    [attribute.class("detail-value")],
                    case commit.parents {
                      [] -> [html.text("(none)")]
                      parents ->
                        list.map(parents, fn(parent) {
                          html.button(
                            [
                              attribute.class("sha-link sha-button mono"),
                              event.on_click(ViewCommit(parent)),
                            ],
                            [html.text(short_sha(parent) <> " ")],
                          )
                        })
                    },
                  ),
                ]),
                html.div([attribute.class("detail-row")], [
                  html.span([attribute.class("detail-label")], [
                    html.text("Message"),
                  ]),
                  html.span([attribute.class("detail-value")], [
                    html.text(option.unwrap(commit.message, "(none)")),
                  ]),
                ]),
              ])
          },
        ])
    },
  ])
}

fn view_git_breadcrumb(object_type: String, sha: String) -> Element(Message) {
  html.div([attribute.class("git-breadcrumb")], [
    html.span([attribute.class("git-breadcrumb-type")], [html.text(object_type)]),
    html.span([attribute.class("mono")], [html.text(short_sha(sha))]),
  ])
}
