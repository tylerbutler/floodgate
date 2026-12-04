//// Floodgate document list for a tenant.

import floodgate_admin/router
import gleam/int
import gleam/list
import gleam/string
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event

// ─────────────────────────────────────────────────────────────────────────────
// Model
// ─────────────────────────────────────────────────────────────────────────────

pub type Document {
  Document(
    id: String,
    tenant_id: String,
    sequence_number: Int,
    session_alive: Bool,
  )
}

pub type PageState {
  Loading
  Loaded
  Error(String)
}

/// Client-side ordering for the loaded document list.
pub type SortKey {
  SequenceDescending
  SequenceAscending
  IdAscending
  ActiveFirst
}

pub type Model {
  Model(
    tenant_id: String,
    documents: List(Document),
    state: PageState,
    search: String,
    sort: SortKey,
  )
}

pub fn init(tenant_id: String) -> Model {
  Model(
    tenant_id: tenant_id,
    documents: [],
    state: Loading,
    search: "",
    sort: SequenceDescending,
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// Messages
// ─────────────────────────────────────────────────────────────────────────────

pub type Message {
  DocumentsLoaded(List(Document))
  LoadError(String)
  Retry
  UpdateSearch(String)
  UpdateSort(String)
}

// ─────────────────────────────────────────────────────────────────────────────
// Update
// ─────────────────────────────────────────────────────────────────────────────

pub fn update(model: Model, message: Message) -> #(Model, Effect(Message)) {
  case message {
    DocumentsLoaded(documents) -> {
      #(Model(..model, documents: documents, state: Loaded), effect.none())
    }

    LoadError(error) -> {
      #(Model(..model, state: Error(error)), effect.none())
    }

    Retry -> {
      #(Model(..model, state: Loading), effect.none())
    }

    UpdateSearch(query) -> {
      #(Model(..model, search: query), effect.none())
    }

    UpdateSort(raw) -> {
      #(Model(..model, sort: parse_sort(raw)), effect.none())
    }
  }
}

fn parse_sort(raw: String) -> SortKey {
  case raw {
    "seq-asc" -> SequenceAscending
    "id-asc" -> IdAscending
    "active-first" -> ActiveFirst
    _ -> SequenceDescending
  }
}

fn sort_value(sort: SortKey) -> String {
  case sort {
    SequenceDescending -> "seq-desc"
    SequenceAscending -> "seq-asc"
    IdAscending -> "id-asc"
    ActiveFirst -> "active-first"
  }
}

/// Filter by a case-insensitive match on the document id, then order. Pure so
/// the behaviour is unit-testable without the view.
pub fn visible_documents(
  documents: List(Document),
  search: String,
  sort: SortKey,
) -> List(Document) {
  let needle = string.lowercase(string.trim(search))
  documents
  |> list.filter(fn(document) {
    needle == "" || string.contains(string.lowercase(document.id), needle)
  })
  |> list.sort(fn(a, b) {
    case sort {
      SequenceDescending -> int.compare(b.sequence_number, a.sequence_number)
      SequenceAscending -> int.compare(a.sequence_number, b.sequence_number)
      IdAscending -> string.compare(a.id, b.id)
      ActiveFirst ->
        case rank_alive(a) == rank_alive(b) {
          True -> int.compare(b.sequence_number, a.sequence_number)
          False -> int.compare(rank_alive(a), rank_alive(b))
        }
    }
  })
}

fn rank_alive(document: Document) -> Int {
  case document.session_alive {
    True -> 0
    False -> 1
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// View
// ─────────────────────────────────────────────────────────────────────────────

pub fn view(model: Model) -> Element(Message) {
  html.div([attribute.class("page document-list-page")], [
    html.div([attribute.class("page-header")], [
      html.div([], [
        html.a(
          [
            attribute.class("back-link"),
            attribute.href(router.to_path(router.TenantDetail(model.tenant_id))),
          ],
          [
            html.text("Back to Tenant"),
          ],
        ),
        html.h1([attribute.class("page-title")], [html.text("Documents")]),
      ]),
    ]),
    view_content(model),
  ])
}

fn view_content(model: Model) -> Element(Message) {
  case model.state {
    Loading ->
      html.div([attribute.class("loading-state"), attribute.role("status")], [
        html.p([], [html.text("Loading documents...")]),
      ])

    Error(message) ->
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
        html.button(
          [attribute.class("btn btn-primary"), event.on_click(Retry)],
          [
            html.text("Retry"),
          ],
        ),
      ])

    Loaded ->
      case model.documents {
        [] ->
          html.div([attribute.class("empty-state card")], [
            html.p([], [html.text("No documents in this tenant.")]),
          ])

        documents -> {
          let total = list.length(documents)
          let shown = visible_documents(documents, model.search, model.sort)
          html.div([attribute.class("document-table card")], [
            view_controls(model),
            view_result_count(list.length(shown), total),
            case shown {
              [] ->
                html.p([attribute.class("no-results")], [
                  html.text("No documents match \"" <> model.search <> "\"."),
                ])
              rows ->
                html.ul(
                  [attribute.class("data-list")],
                  list.map(rows, fn(document) {
                    view_document_row(model, document)
                  }),
                )
            },
          ])
        }
      }
  }
}

fn view_controls(model: Model) -> Element(Message) {
  html.div([attribute.class("list-controls")], [
    html.div([attribute.class("control control-search")], [
      html.label([attribute.for("doc-search")], [html.text("Search documents")]),
      html.input([
        attribute.id("doc-search"),
        attribute.class("search-input"),
        attribute.type_("search"),
        attribute.value(model.search),
        attribute.placeholder("Filter by document ID"),
        event.on_input(UpdateSearch),
      ]),
    ]),
    html.div([attribute.class("control")], [
      html.label([attribute.for("doc-sort")], [html.text("Sort")]),
      html.select(
        [
          attribute.id("doc-sort"),
          attribute.class("sort-select"),
          event.on_change(UpdateSort),
        ],
        [
          sort_option("seq-desc", "Sequence (high → low)", model.sort),
          sort_option("seq-asc", "Sequence (low → high)", model.sort),
          sort_option("id-asc", "ID (A–Z)", model.sort),
          sort_option("active-first", "Active sessions first", model.sort),
        ],
      ),
    ]),
  ])
}

fn sort_option(
  value: String,
  label_text: String,
  current: SortKey,
) -> Element(Message) {
  html.option(
    [attribute.value(value), attribute.selected(value == sort_value(current))],
    label_text,
  )
}

fn view_result_count(shown: Int, total: Int) -> Element(Message) {
  let text_value = case shown == total {
    True -> int.to_string(total) <> " document" <> plural(total)
    False ->
      int.to_string(shown)
      <> " of "
      <> int.to_string(total)
      <> " document"
      <> plural(total)
  }
  html.p([attribute.class("list-result-count"), attribute.role("status")], [
    html.text(text_value),
  ])
}

fn plural(count: Int) -> String {
  case count {
    1 -> ""
    _ -> "s"
  }
}

fn view_document_row(model: Model, document: Document) -> Element(Message) {
  html.li([attribute.class("data-row")], [
    html.a(
      [
        attribute.href(
          router.to_path(router.DocumentDetail(model.tenant_id, document.id)),
        ),
      ],
      [
        html.span([attribute.class("doc-id mono")], [html.text(document.id)]),
        html.span([attribute.class("doc-meta")], [
          html.span([attribute.class("doc-sn")], [
            html.text("Sequence " <> int.to_string(document.sequence_number)),
          ]),
          html.span(
            [
              attribute.class(case document.session_alive {
                True -> "status-dot status-active"
                False -> "status-dot status-inactive"
              }),
              attribute.aria_hidden(True),
            ],
            [],
          ),
          html.span([attribute.class("status-label")], [
            html.text(case document.session_alive {
              True -> "Active"
              False -> "Inactive"
            }),
          ]),
        ]),
      ],
    ),
  ])
}
