//// Floodgate admin login page.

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
    error: Option(String),
    loading: Bool,
    /// True once the operator chose GitHub sign-in and a full-page redirect to
    /// the OAuth provider is under way.
    github_redirecting: Bool,
    /// Set when form is submitted; parent should check and make API call
    pending_submit: Option(SubmitData),
  )
}

pub fn init() -> Model {
  Model(
    email: "",
    password: "",
    error: None,
    loading: False,
    github_redirecting: False,
    pending_submit: None,
  )
}

/// Reflect that a GitHub OAuth redirect is starting, so the UI can show
/// progress before the browser leaves the page.
pub fn start_github_redirect(model: Model) -> Model {
  Model(..model, github_redirecting: True, error: None)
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
  Submit
  GithubLogin
}

/// Data emitted when form is submitted
pub type SubmitData {
  SubmitData(email: String, password: String)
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

    Submit -> {
      // Ignore repeat submits while a sign-in is already in flight.
      case model.loading {
        True -> #(model, effect.none())
        False -> {
          let data = SubmitData(email: model.email, password: model.password)
          #(Model(..model, pending_submit: Some(data)), effect.none())
        }
      }
    }

    GithubLogin -> {
      // Handled by parent
      #(model, effect.none())
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// View
// ─────────────────────────────────────────────────────────────────────────────

pub fn view(model: Model, password_authentication: Bool) -> Element(Message) {
  html.div([attribute.class("auth-page login-page")], [
    html.div([attribute.class("auth-card")], [
      html.h1([attribute.class("auth-title")], [html.text("Sign In")]),
      view_error(model.error),
      case password_authentication {
        True ->
          html.form(
            [attribute.class("auth-form"), event.on_submit(fn(_) { Submit })],
            [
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
                  attribute.placeholder("Your password"),
                  attribute.value(model.password),
                  event.on_input(UpdatePassword),
                  attribute.required(True),
                ]),
              ]),
              html.button(
                [
                  attribute.type_("submit"),
                  attribute.class("btn btn-primary"),
                  attribute.disabled(model.loading || model.github_redirecting),
                ],
                [
                  case model.loading {
                    True -> html.text("Signing in...")
                    False -> html.text("Sign In")
                  },
                ],
              ),
            ],
          )
        False -> element.none()
      },
      case password_authentication {
        True ->
          html.div([attribute.class("auth-divider")], [
            html.span([], [html.text("or")]),
          ])
        False -> element.none()
      },
      html.button(
        [
          attribute.type_("button"),
          attribute.class("btn btn-github"),
          event.on_click(GithubLogin),
          attribute.disabled(model.loading || model.github_redirecting),
        ],
        [
          case model.github_redirecting {
            True -> html.text("Redirecting to GitHub…")
            False -> html.text("Sign in with GitHub")
          },
        ],
      ),
      case model.github_redirecting {
        True ->
          html.p(
            [
              attribute.class("auth-footer"),
              attribute.role("status"),
              attribute.aria_live("polite"),
            ],
            [html.text("Taking you to GitHub to sign in…")],
          )
        False -> element.none()
      },
      case password_authentication {
        True ->
          html.p([attribute.class("auth-footer")], [
            html.text("Don't have an account? "),
            html.a([attribute.href("/admin/register")], [html.text("Register")]),
          ])
        False -> element.none()
      },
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
