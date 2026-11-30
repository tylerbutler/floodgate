//// Floodgate admin registration page.

import gleam/option.{type Option, None, Some}
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event

// ─────────────────────────────────────────────────────────────────────────────
// Model
// ─────────────────────────────────────────────────────────────────────────────

pub type Model {
  Model(
    email: String,
    password: String,
    confirm_password: String,
    display_name: String,
    error: Option(String),
    loading: Bool,
    /// Set when form is submitted; parent should check and make API call
    pending_submit: Option(SubmitData),
  )
}

pub fn init() -> Model {
  Model(
    email: "",
    password: "",
    confirm_password: "",
    display_name: "",
    error: None,
    loading: False,
    pending_submit: None,
  )
}

/// Clear the pending submit and set loading state
pub fn start_loading(model: Model) -> Model {
  Model(..model, loading: True, pending_submit: None, error: None)
}

/// Handle API error
pub fn set_error(model: Model, error: String) -> Model {
  Model(..model, loading: False, error: Some(error))
}

/// Get pending submission data if any
pub fn get_pending_submit(model: Model) -> Option(SubmitData) {
  model.pending_submit
}

// ─────────────────────────────────────────────────────────────────────────────
// Messages
// ─────────────────────────────────────────────────────────────────────────────

pub type Message {
  UpdateEmail(String)
  UpdatePassword(String)
  UpdateConfirmPassword(String)
  UpdateDisplayName(String)
  Submit
}

/// Data emitted when form is submitted
pub type SubmitData {
  SubmitData(email: String, password: String, display_name: String)
}

// ─────────────────────────────────────────────────────────────────────────────
// Update
// ─────────────────────────────────────────────────────────────────────────────

pub fn update(model: Model, message: Message) -> #(Model, Effect(Message)) {
  case message {
    UpdateEmail(email) -> #(Model(..model, email: email), effect.none())

    UpdatePassword(password) -> #(
      Model(..model, password: password),
      effect.none(),
    )

    UpdateConfirmPassword(password) -> #(
      Model(..model, confirm_password: password),
      effect.none(),
    )

    UpdateDisplayName(name) -> #(
      Model(..model, display_name: name),
      effect.none(),
    )

    Submit -> {
      // Ignore repeat submits while a registration is already in flight.
      case model.loading {
        True -> #(model, effect.none())
        False ->
          // Validate passwords match
          case model.password == model.confirm_password {
            False -> {
              let model = Model(..model, error: Some("Passwords do not match"))
              #(model, effect.none())
            }
            True -> {
              // Set pending_submit so parent can make API call
              let data =
                SubmitData(
                  email: model.email,
                  password: model.password,
                  display_name: model.display_name,
                )
              #(Model(..model, pending_submit: Some(data)), effect.none())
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
  html.div([attribute.class("auth-page register-page")], [
    html.div([attribute.class("auth-card")], [
      html.h1([attribute.class("auth-title")], [html.text("Create Account")]),
      view_error(model.error),
      html.form(
        [attribute.class("auth-form"), event.on_submit(fn(_) { Submit })],
        [
          html.div([attribute.class("form-group")], [
            html.label([attribute.for("display_name")], [
              html.text("Display Name"),
            ]),
            html.input([
              attribute.type_("text"),
              attribute.id("display_name"),
              attribute.placeholder("Your name"),
              attribute.value(model.display_name),
              event.on_input(UpdateDisplayName),
            ]),
          ]),
          html.div([attribute.class("form-group")], [
            html.label([attribute.for("email")], [html.text("Email")]),
            html.input([
              attribute.type_("email"),
              attribute.id("email"),
              attribute.placeholder("you@example.com"),
              attribute.value(model.email),
              event.on_input(UpdateEmail),
              attribute.required(True),
            ]),
          ]),
          html.div([attribute.class("form-group")], [
            html.label([attribute.for("password")], [html.text("Password")]),
            html.input([
              attribute.type_("password"),
              attribute.id("password"),
              attribute.placeholder("At least 8 characters"),
              attribute.value(model.password),
              event.on_input(UpdatePassword),
              attribute.required(True),
              attribute.attribute("minlength", "8"),
            ]),
          ]),
          html.div([attribute.class("form-group")], [
            html.label([attribute.for("confirm_password")], [
              html.text("Confirm Password"),
            ]),
            html.input([
              attribute.type_("password"),
              attribute.id("confirm_password"),
              attribute.placeholder("Confirm your password"),
              attribute.value(model.confirm_password),
              event.on_input(UpdateConfirmPassword),
              attribute.required(True),
            ]),
          ]),
          html.button(
            [
              attribute.type_("submit"),
              attribute.class("btn btn-primary"),
              attribute.disabled(model.loading),
            ],
            [
              case model.loading {
                True -> html.text("Creating account...")
                False -> html.text("Create Account")
              },
            ],
          ),
        ],
      ),
      html.p([attribute.class("auth-footer")], [
        html.text("Already have an account? "),
        html.a([attribute.href("/admin/login")], [html.text("Sign in")]),
      ]),
    ]),
  ])
}

fn view_error(error: Option(String)) -> Element(Message) {
  case error {
    Some(message) ->
      html.div([attribute.class("alert alert-error"), attribute.role("alert")], [
        html.span([attribute.class("alert-icon"), attribute.aria_hidden(True)], [
          html.text("!"),
        ]),
        html.span([attribute.class("alert-message")], [html.text(message)]),
      ])
    None -> element.none()
  }
}
