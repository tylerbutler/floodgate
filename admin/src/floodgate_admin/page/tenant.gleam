//// Floodgate tenant list page.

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

pub type Tenant {
  Tenant(id: String, name: String)
}

pub type PageState {
  Loading
  Loaded
  Error(String)
}

/// Client-side ordering for the loaded tenant list.
pub type SortKey {
  NameAscending
  NameDescending
  IdAscending
}

pub type Model {
  Model(tenants: List(Tenant), state: PageState, search: String, sort: SortKey)
}

pub fn init() -> Model {
  Model(tenants: [], state: Loading, search: "", sort: NameAscending)
}

// ─────────────────────────────────────────────────────────────────────────────
// Messages
// ─────────────────────────────────────────────────────────────────────────────

pub type Message {
  LoadTenants
  TenantsLoaded(List(Tenant))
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
    LoadTenants -> {
      #(Model(..model, state: Loading), effect.none())
    }

    TenantsLoaded(tenants) -> {
      #(Model(..model, tenants: tenants, state: Loaded), effect.none())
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
    "name-desc" -> NameDescending
    "id-asc" -> IdAscending
    _ -> NameAscending
  }
}

fn sort_value(sort: SortKey) -> String {
  case sort {
    NameAscending -> "name-asc"
    NameDescending -> "name-desc"
    IdAscending -> "id-asc"
  }
}

/// Filter by a case-insensitive match on name or id, then order. Pure so the
/// behaviour is unit-testable without the view.
pub fn visible_tenants(
  tenants: List(Tenant),
  search: String,
  sort: SortKey,
) -> List(Tenant) {
  let needle = string.lowercase(string.trim(search))
  tenants
  |> list.filter(fn(tenant) {
    needle == ""
    || string.contains(string.lowercase(tenant.name), needle)
    || string.contains(string.lowercase(tenant.id), needle)
  })
  |> list.sort(fn(a, b) {
    case sort {
      NameAscending ->
        string.compare(string.lowercase(a.name), string.lowercase(b.name))
      NameDescending ->
        string.compare(string.lowercase(b.name), string.lowercase(a.name))
      IdAscending -> string.compare(a.id, b.id)
    }
  })
}

// ─────────────────────────────────────────────────────────────────────────────
// View
// ─────────────────────────────────────────────────────────────────────────────

pub fn view(model: Model) -> Element(Message) {
  html.div([attribute.class("page tenants-page")], [
    html.div([attribute.class("page-header")], [
      html.h1([attribute.class("page-title")], [html.text("Tenants")]),
      html.a(
        [
          attribute.class("btn btn-primary"),
          attribute.href("/admin/tenants/new"),
        ],
        [
          html.text("Create Tenant"),
        ],
      ),
    ]),
    view_content(model),
  ])
}

fn view_content(model: Model) -> Element(Message) {
  case model.state {
    Loading ->
      html.div([attribute.class("loading-state"), attribute.role("status")], [
        html.p([], [html.text("Loading tenants...")]),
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
      case model.tenants {
        [] ->
          html.div([attribute.class("empty-state card")], [
            html.p([], [html.text("No tenants registered yet.")]),
            html.a(
              [
                attribute.class("btn btn-primary"),
                attribute.href("/admin/tenants/new"),
              ],
              [
                html.text("Create Your First Tenant"),
              ],
            ),
          ])

        tenants -> {
          let total = list.length(tenants)
          let shown = visible_tenants(tenants, model.search, model.sort)
          html.div([attribute.class("tenant-table card")], [
            view_controls(model),
            view_result_count(list.length(shown), total),
            case shown {
              [] ->
                html.p([attribute.class("no-results")], [
                  html.text("No tenants match \"" <> model.search <> "\"."),
                ])
              rows ->
                html.ul(
                  [attribute.class("tenant-list")],
                  list.map(rows, fn(tenant) {
                    html.li([attribute.class("tenant-row")], [
                      html.a(
                        [
                          attribute.href(
                            router.to_path(router.TenantDetail(tenant.id)),
                          ),
                        ],
                        [
                          html.span([attribute.class("tenant-name")], [
                            html.text(tenant.name),
                          ]),
                          html.span([attribute.class("tenant-id")], [
                            html.text(tenant.id),
                          ]),
                        ],
                      ),
                    ])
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
      html.label([attribute.for("tenant-search")], [html.text("Search tenants")]),
      html.input([
        attribute.id("tenant-search"),
        attribute.class("search-input"),
        attribute.type_("search"),
        attribute.value(model.search),
        attribute.placeholder("Filter by name or ID"),
        event.on_input(UpdateSearch),
      ]),
    ]),
    html.div([attribute.class("control")], [
      html.label([attribute.for("tenant-sort")], [html.text("Sort")]),
      html.select(
        [
          attribute.id("tenant-sort"),
          attribute.class("sort-select"),
          event.on_change(UpdateSort),
        ],
        [
          sort_option("name-asc", "Name (A–Z)", model.sort),
          sort_option("name-desc", "Name (Z–A)", model.sort),
          sort_option("id-asc", "ID (A–Z)", model.sort),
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
    True -> int.to_string(total) <> " tenant" <> plural(total)
    False ->
      int.to_string(shown)
      <> " of "
      <> int.to_string(total)
      <> " tenant"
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
