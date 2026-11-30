//// Floodgate tenant form; the server generates the ID and secrets.

import gleam/option.{type Option, None, Some}
import gleam/string
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event

// ─────────────────────────────────────────────────────────────────────────────
// Model
// ─────────────────────────────────────────────────────────────────────────────

pub type FormState {
  Idle
  Submitting
  Error(String)
}

pub type Model {
  Model(name: String, state: FormState, pending_submit: Option(String))
}

pub fn init() -> Model {
  Model(name: "", state: Idle, pending_submit: None)
}

pub fn start_loading(model: Model) -> Model {
  Model(..model, state: Submitting, pending_submit: None)
}

pub fn set_error(model: Model, error: String) -> Model {
  Model(..model, state: Error(error))
}

pub fn get_pending_submit(model: Model) -> Option(String) {
  model.pending_submit
}

// ─────────────────────────────────────────────────────────────────────────────
// Messages
// ─────────────────────────────────────────────────────────────────────────────

pub type Message {
  UpdateName(String)
  Submit
}

// ─────────────────────────────────────────────────────────────────────────────
// Update
// ─────────────────────────────────────────────────────────────────────────────

pub fn update(model: Model, message: Message) -> #(Model, Effect(Message)) {
  case message {
    UpdateName(name) -> #(Model(..model, name: name), effect.none())

    Submit -> {
      // Ignore repeat submits while a tenant create is already in flight, so a
      // double-click can't create two tenant.
      case model.state {
        Submitting -> #(model, effect.none())
        Idle | Error(_) -> {
          let trimmed = string.trim(model.name)
          case string.is_empty(trimmed) {
            True -> #(
              Model(..model, state: Error("Name is required")),
              effect.none(),
            )
            False -> #(
              Model(..model, pending_submit: Some(trimmed)),
              effect.none(),
            )
          }
        }
      }
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// View
// ─────────────────────────────────────────────────────────────────────────────

pub fn view(model: Model) -> Element(Message) {
  let is_submitting = case model.state {
    Submitting -> True
    Idle | Error(_) -> False
  }

  html.div([attribute.class("page tenant-new-page")], [
    html.div([attribute.class("page-header")], [
      html.a([attribute.class("back-link"), attribute.href("/admin/tenants")], [
        html.text("Back to Tenants"),
      ]),
      html.h1([attribute.class("page-title")], [html.text("Create Tenant")]),
    ]),
    html.div([attribute.class("card form-card")], [
      view_error(model.state),
      html.form(
        [attribute.class("tenant-form"), event.on_submit(fn(_) { Submit })],
        [
          html.div([attribute.class("form-group")], [
            html.label([attribute.for("name")], [html.text("Name")]),
            html.input([
              attribute.type_("text"),
              attribute.id("name"),
              attribute.placeholder("My Application"),
              attribute.value(model.name),
              event.on_input(UpdateName),
              attribute.required(True),
            ]),
            html.p([attribute.class("form-help")], [
              html.text(
                "A display name for this tenant. The tenant ID and secrets will be generated automatically.",
              ),
            ]),
          ]),
          html.button(
            [
              attribute.type_("submit"),
              attribute.class("btn btn-primary"),
              attribute.disabled(is_submitting),
            ],
            [
              case is_submitting {
                True -> html.text("Creating...")
                False -> html.text("Create Tenant")
              },
            ],
          ),
        ],
      ),
    ]),
  ])
}

fn view_error(state: FormState) -> Element(Message) {
  case state {
    Error(message) ->
      html.div([attribute.class("alert alert-error"), attribute.role("alert")], [
        html.span([attribute.class("alert-icon"), attribute.aria_hidden(True)], [
          html.text("!"),
        ]),
        html.span([attribute.class("alert-message")], [html.text(message)]),
      ])
    Idle | Submitting -> element.none()
  }
}
