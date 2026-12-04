//// Floodgate dashboard page component.

import floodgate_admin/router
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html

pub type Tenant {
  Tenant(id: String, name: String)
}

pub type Model {
  Model(tenants: List(Tenant), loading: Bool, error: Option(String))
}

pub fn init() -> Model {
  Model(tenants: [], loading: False, error: None)
}

pub type Message {
  TenantsLoaded(List(Tenant))
  LoadError(String)
}

pub fn update(model: Model, message: Message) -> #(Model, Effect(Message)) {
  case message {
    TenantsLoaded(tenants) -> {
      #(Model(tenants: tenants, loading: False, error: None), effect.none())
    }

    LoadError(error) -> {
      #(Model(..model, error: Some(error), loading: False), effect.none())
    }
  }
}

pub fn start_loading(model: Model) -> Model {
  Model(..model, loading: True, error: None)
}

pub fn view(model: Model) -> Element(Message) {
  html.div([attribute.class("page dashboard")], [
    html.h1([attribute.class("page-title")], [html.text("Dashboard")]),
    html.div([attribute.class("dashboard-content")], [
      view_welcome(),
      view_tenants_section(model),
    ]),
  ])
}

fn view_welcome() -> Element(Message) {
  html.div([attribute.class("card welcome-card")], [
    html.h2([], [html.text("Welcome to Floodgate Admin")]),
    html.p([], [
      html.text(
        "Manage your tenants, users, and document access from this dashboard.",
      ),
    ]),
  ])
}

fn view_tenants_section(model: Model) -> Element(Message) {
  html.div([attribute.class("card tenants-card")], [
    html.h2([], [html.text("Your Tenants")]),
    case model.loading {
      True ->
        html.p([attribute.class("loading"), attribute.role("status")], [
          html.text("Loading tenants..."),
        ])
      False ->
        case model.error {
          Some(error) ->
            html.div(
              [attribute.class("alert alert-error"), attribute.role("alert")],
              [
                html.span(
                  [attribute.class("alert-icon"), attribute.aria_hidden(True)],
                  [
                    html.text("!"),
                  ],
                ),
                html.span([attribute.class("alert-message")], [html.text(error)]),
              ],
            )
          None ->
            case model.tenants {
              [] ->
                html.div([attribute.class("empty-state")], [
                  html.p([], [html.text("You don't have any tenants yet.")]),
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
              tenants -> view_tenant_preview(tenants)
            }
        }
    },
  ])
}

fn view_tenant_preview(tenants: List(Tenant)) -> Element(Message) {
  let count = list.length(tenants)
  let preview = list.take(tenants, 5)

  html.div([], [
    html.p([attribute.class("tenant-count")], [
      html.text(
        int.to_string(count)
        <> " tenant"
        <> case count {
          1 -> ""
          _ -> "s"
        }
        <> " registered",
      ),
    ]),
    html.ul(
      [attribute.class("tenant-list")],
      list.map(preview, fn(tenant) {
        html.li([attribute.class("tenant-item")], [
          html.a(
            [attribute.href(router.to_path(router.TenantDetail(tenant.id)))],
            [
              html.text(tenant.name),
              html.span([attribute.class("tenant-id-small")], [
                html.text(" (" <> tenant.id <> ")"),
              ]),
            ],
          ),
        ])
      }),
    ),
    case count > 5 {
      True ->
        html.a(
          [attribute.class("view-all-link"), attribute.href("/admin/tenants")],
          [
            html.text("View all " <> int.to_string(count) <> " tenants"),
          ],
        )
      False ->
        html.a(
          [attribute.class("view-all-link"), attribute.href("/admin/tenants")],
          [
            html.text("View all tenants"),
          ],
        )
    },
  ])
}
