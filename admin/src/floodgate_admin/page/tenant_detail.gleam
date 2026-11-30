//// Floodgate tenant detail with dual secret display and per-slot rotation.

import floodgate_admin/api.{type SecretSlot, Primary, Standby}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/string
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event

@external(javascript, "../../floodgate_admin_ffi.mjs", "copy_to_clipboard")
fn copy_to_clipboard(value: String, on_result: fn(Bool) -> Nil) -> Nil

// ─────────────────────────────────────────────────────────────────────────────
// Model
// ─────────────────────────────────────────────────────────────────────────────

pub type PageState {
  Loading
  Loaded
  NotFound
  Error(String)
}

pub type SecretSlotState {
  SlotIdle
  SlotConfirming(confirmation_input: String)
  SlotSubmitting
  SlotSuccess(String)
  SlotError(String)
}

pub type DeleteState {
  DeleteHidden
  DeleteConfirming(confirmation_input: String)
  DeleteSubmitting
  DeleteError(String)
}

pub type CopyState {
  CopyIdle
  CopySuccess(String)
  CopyError(String)
}

pub type Model {
  Model(
    tenant_id: String,
    tenant_name: String,
    state: PageState,
    secret1_visible: Bool,
    secret2_visible: Bool,
    secret1_value: String,
    secret2_value: String,
    secret1_state: SecretSlotState,
    secret2_state: SecretSlotState,
    delete_state: DeleteState,
    pending_regenerate: Option(SecretSlot),
    pending_delete: Bool,
    document_count: Option(Int),
    copy_state: CopyState,
  )
}

pub fn init(tenant_id: String) -> Model {
  Model(
    tenant_id: tenant_id,
    tenant_name: "",
    state: Loading,
    secret1_visible: False,
    secret2_visible: False,
    secret1_value: "",
    secret2_value: "",
    secret1_state: SlotIdle,
    secret2_state: SlotIdle,
    delete_state: DeleteHidden,
    pending_regenerate: None,
    pending_delete: False,
    document_count: None,
    copy_state: CopyIdle,
  )
}

pub fn set_loaded(
  model: Model,
  name: String,
  secret1: String,
  secret2: String,
) -> Model {
  Model(
    ..model,
    state: Loaded,
    tenant_name: name,
    secret1_value: secret1,
    secret2_value: secret2,
  )
}

pub fn set_loaded_with_secrets(
  model: Model,
  name: String,
  secret1: String,
  secret2: String,
) -> Model {
  Model(
    ..model,
    state: Loaded,
    tenant_name: name,
    secret1_value: secret1,
    secret2_value: secret2,
    secret1_visible: True,
    secret2_visible: True,
  )
}

pub fn set_not_found(model: Model) -> Model {
  Model(..model, state: NotFound)
}

pub fn set_error(model: Model, error: String) -> Model {
  Model(..model, state: Error(error))
}

pub fn get_pending_regenerate(model: Model) -> Option(SecretSlot) {
  model.pending_regenerate
}

pub fn start_regenerate_loading(model: Model, slot: SecretSlot) -> Model {
  case slot {
    Primary ->
      Model(..model, secret1_state: SlotSubmitting, pending_regenerate: None)
    Standby ->
      Model(..model, secret2_state: SlotSubmitting, pending_regenerate: None)
  }
}

pub fn set_regenerate_success(
  model: Model,
  slot: SecretSlot,
  new_secret: String,
) -> Model {
  case slot {
    Primary ->
      Model(
        ..model,
        secret1_state: SlotSuccess(
          "Secret 1 rotated. Copy this value and update affected clients now.",
        ),
        secret1_value: new_secret,
        secret1_visible: True,
      )
    Standby ->
      Model(
        ..model,
        secret2_state: SlotSuccess(
          "Secret 2 rotated. Copy this value and update affected clients now.",
        ),
        secret2_value: new_secret,
        secret2_visible: True,
      )
  }
}

pub fn set_regenerate_error(
  model: Model,
  slot: SecretSlot,
  error: String,
) -> Model {
  case slot {
    Primary -> Model(..model, secret1_state: SlotError(error))
    Standby -> Model(..model, secret2_state: SlotError(error))
  }
}

pub fn start_delete_loading(model: Model) -> Model {
  Model(..model, delete_state: DeleteSubmitting, pending_delete: False)
}

pub fn get_pending_delete(model: Model) -> Bool {
  model.pending_delete
}

pub fn set_delete_error(model: Model, error: String) -> Model {
  Model(..model, delete_state: DeleteError(error))
}

pub fn set_document_count(model: Model, count: Int) -> Model {
  Model(..model, document_count: Some(count))
}

// ─────────────────────────────────────────────────────────────────────────────
// Messages
// ─────────────────────────────────────────────────────────────────────────────

pub type Message {
  ToggleSecret1Visible
  ToggleSecret2Visible
  RequestRegenerate(SecretSlot)
  UpdateRegenerateConfirmation(SecretSlot, String)
  ConfirmRegenerate(SecretSlot)
  CancelRegenerate(SecretSlot)
  ShowDeleteConfirm
  HideDeleteConfirm
  UpdateDeleteConfirmation(String)
  ConfirmDelete
  CopyTenantId
  CopySecret(SecretSlot)
  CopyFinished(String, Bool)
}

// ─────────────────────────────────────────────────────────────────────────────
// Update
// ─────────────────────────────────────────────────────────────────────────────

pub fn update(model: Model, message: Message) -> #(Model, Effect(Message)) {
  case message {
    ToggleSecret1Visible -> #(
      Model(..model, secret1_visible: !model.secret1_visible),
      effect.none(),
    )

    ToggleSecret2Visible -> #(
      Model(..model, secret2_visible: !model.secret2_visible),
      effect.none(),
    )

    RequestRegenerate(slot) -> {
      case slot {
        Primary -> #(
          Model(..model, secret1_state: SlotConfirming("")),
          effect.none(),
        )
        Standby -> #(
          Model(..model, secret2_state: SlotConfirming("")),
          effect.none(),
        )
      }
    }

    UpdateRegenerateConfirmation(slot, input) -> {
      case slot {
        Primary -> #(
          Model(..model, secret1_state: SlotConfirming(input)),
          effect.none(),
        )
        Standby -> #(
          Model(..model, secret2_state: SlotConfirming(input)),
          effect.none(),
        )
      }
    }

    ConfirmRegenerate(slot) -> {
      let slot_state = case slot {
        Primary -> model.secret1_state
        Standby -> model.secret2_state
      }
      case slot_state {
        SlotConfirming("REGENERATE") -> #(
          Model(..model, pending_regenerate: Some(slot)),
          effect.none(),
        )
        SlotIdle
        | SlotConfirming(_)
        | SlotSubmitting
        | SlotSuccess(_)
        | SlotError(_) -> #(model, effect.none())
      }
    }

    CancelRegenerate(slot) -> {
      case slot {
        Primary -> #(Model(..model, secret1_state: SlotIdle), effect.none())
        Standby -> #(Model(..model, secret2_state: SlotIdle), effect.none())
      }
    }

    ShowDeleteConfirm -> #(
      Model(..model, delete_state: DeleteConfirming("")),
      effect.none(),
    )

    HideDeleteConfirm -> #(
      Model(..model, delete_state: DeleteHidden),
      effect.none(),
    )

    UpdateDeleteConfirmation(input) -> #(
      Model(..model, delete_state: DeleteConfirming(input)),
      effect.none(),
    )

    ConfirmDelete -> {
      case model.delete_state {
        DeleteConfirming(input) if input == model.tenant_id -> {
          #(Model(..model, pending_delete: True), effect.none())
        }
        DeleteHidden
        | DeleteConfirming(_)
        | DeleteSubmitting
        | DeleteError(_) -> #(model, effect.none())
      }
    }

    CopyTenantId -> #(model, copy_effect(model.tenant_id, "Tenant ID"))

    CopySecret(slot) -> {
      let value = case slot {
        Primary -> model.secret1_value
        Standby -> model.secret2_value
      }
      #(model, copy_effect(value, secret_slot_label(slot)))
    }

    CopyFinished(label, True) -> #(
      Model(..model, copy_state: CopySuccess(label <> " copied.")),
      effect.none(),
    )

    CopyFinished(label, False) -> #(
      Model(
        ..model,
        copy_state: CopyError(
          label <> " could not be copied. Select it and copy it manually.",
        ),
      ),
      effect.none(),
    )
  }
}

fn copy_effect(value: String, label: String) -> Effect(Message) {
  effect.from(fn(dispatch) {
    copy_to_clipboard(value, fn(success) {
      dispatch(CopyFinished(label, success))
    })
    Nil
  })
}

// ─────────────────────────────────────────────────────────────────────────────
// View
// ─────────────────────────────────────────────────────────────────────────────

pub fn view(model: Model) -> Element(Message) {
  html.div([attribute.class("page tenant-detail-page")], [
    html.div([attribute.class("page-header")], [
      html.a([attribute.class("back-link"), attribute.href("/admin/tenants")], [
        html.text("Back to Tenants"),
      ]),
      html.h1([attribute.class("page-title")], [
        html.text("Tenant: " <> model.tenant_name),
      ]),
    ]),
    view_content(model),
  ])
}

fn view_content(model: Model) -> Element(Message) {
  case model.state {
    Loading ->
      html.div([attribute.class("loading-state"), attribute.role("status")], [
        html.p([], [html.text("Loading tenant...")]),
      ])

    NotFound ->
      html.div([attribute.class("empty-state card")], [
        html.p([], [html.text("Tenant not found.")]),
        html.a([attribute.href("/admin/tenants")], [
          html.text("Back to Tenants"),
        ]),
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
      ])

    Loaded ->
      html.div([attribute.class("tenant-detail-content")], [
        view_copy_state(model.copy_state),
        view_info(model),
        view_connection_urls(model),
        view_rotation_help(),
        view_secret_card(model, Primary),
        view_secret_card(model, Standby),
        view_delete_section(model),
      ])
  }
}

fn view_copy_state(state: CopyState) -> Element(Message) {
  case state {
    CopyIdle -> element.none()
    CopySuccess(message) ->
      html.div(
        [
          attribute.class("alert alert-success"),
          attribute.role("status"),
          attribute.aria_live("polite"),
        ],
        [html.span([attribute.class("alert-message")], [html.text(message)])],
      )
    CopyError(message) ->
      html.div([attribute.class("alert alert-error"), attribute.role("alert")], [
        html.span([attribute.class("alert-message")], [html.text(message)]),
      ])
  }
}

fn view_info(model: Model) -> Element(Message) {
  html.div([attribute.class("card")], [
    html.h2([], [html.text("Tenant Information")]),
    html.div([attribute.class("detail-row")], [
      html.span([attribute.class("detail-label")], [html.text("ID")]),
      html.div([attribute.class("detail-value-with-action")], [
        html.code([attribute.class("detail-value")], [
          html.text(model.tenant_id),
        ]),
        html.button(
          [
            attribute.class("btn btn-secondary btn-sm"),
            event.on_click(CopyTenantId),
          ],
          [html.text("Copy ID")],
        ),
      ]),
    ]),
    html.div([attribute.class("detail-row")], [
      html.span([attribute.class("detail-label")], [html.text("Name")]),
      html.span([attribute.class("detail-value")], [
        html.text(model.tenant_name),
      ]),
    ]),
    html.div([attribute.class("detail-row")], [
      html.span([attribute.class("detail-label")], [html.text("Documents")]),
      html.a(
        [
          attribute.class("btn btn-secondary btn-sm"),
          attribute.href("/admin/tenants/" <> model.tenant_id <> "/documents"),
        ],
        [
          html.text(case model.document_count {
            Some(count) -> "View Documents (" <> int.to_string(count) <> ")"
            None -> "View Documents"
          }),
        ],
      ),
    ]),
  ])
}

fn derive_socket_url(http_url: String) -> String {
  case string.starts_with(http_url, "https://") {
    True -> "wss://" <> string.drop_start(http_url, 8) <> "/socket"
    False ->
      case string.starts_with(http_url, "http://") {
        True -> "ws://" <> string.drop_start(http_url, 7) <> "/socket"
        False -> "ws://" <> http_url <> "/socket"
      }
  }
}

fn view_connection_urls(model: Model) -> Element(Message) {
  let origin = api.get_origin()
  let socket_url = derive_socket_url(origin)
  let token_mint_url =
    origin <> "/api/tenants/" <> model.tenant_id <> "/token-mint"

  html.div([attribute.class("card")], [
    html.h2([], [html.text("Connection URLs")]),
    html.p([attribute.class("form-help")], [
      html.text("Use these URLs to connect client applications to this tenant."),
    ]),
    html.div([attribute.class("detail-row")], [
      html.span([attribute.class("detail-label")], [html.text("HTTP URL")]),
      html.code([attribute.class("detail-value")], [html.text(origin)]),
    ]),
    html.div([attribute.class("detail-row")], [
      html.span([attribute.class("detail-label")], [html.text("WebSocket URL")]),
      html.code([attribute.class("detail-value")], [html.text(socket_url)]),
    ]),
    html.div([attribute.class("detail-row")], [
      html.span([attribute.class("detail-label")], [html.text("Token Mint")]),
      html.code([attribute.class("detail-value")], [html.text(token_mint_url)]),
    ]),
    html.div([attribute.class("detail-row")], [
      html.span([attribute.class("detail-label")], [html.text("Client Config")]),
      html.pre([attribute.class("code-block")], [
        html.code([], [
          html.text(
            "import { FloodgateClient } from \"@tylerbu/floodgate-client\";\n\n"
            <> "const client = new FloodgateClient({\n"
            <> "  connection: {\n"
            <> "    httpUrl: \""
            <> origin
            <> "\",\n"
            <> "    socketUrl: \""
            <> socket_url
            <> "\",\n"
            <> "    tenantId: \""
            <> model.tenant_id
            <> "\",\n"
            <> "    tokenProvider,\n"
            <> "    user,\n"
            <> "  }\n"
            <> "});",
          ),
        ]),
      ]),
    ]),
  ])
}

fn view_rotation_help() -> Element(Message) {
  html.div([attribute.class("card help-card")], [
    html.h2([], [html.text("How secret rotation works")]),
    html.p([], [
      html.text(
        "This tenant has two signing secrets. Both verify client tokens, but "
        <> "only the Primary (Secret 1) signs newly minted tokens. Rotating one "
        <> "slot replaces just that value and leaves the other working, so you "
        <> "can retire a secret without downtime.",
      ),
    ]),
    html.p([attribute.class("help-subhead")], [
      html.text("Zero-downtime rotation"),
    ]),
    html.ol([attribute.class("steps")], [
      html.li([], [
        html.text(
          "Rotate the Standby (Secret 2) to generate the next secret. The "
          <> "Primary keeps verifying, so current tokens stay valid.",
        ),
      ]),
      html.li([], [
        html.text(
          "Update your clients or token service to sign with the new Standby "
          <> "value. Both secrets verify during the switch.",
        ),
      ]),
      html.li([], [
        html.text(
          "Once all traffic uses the new value, rotate the Primary (Secret 1) "
          <> "to retire the old secret.",
        ),
      ]),
    ]),
    html.p([attribute.class("help-warning")], [
      html.text(
        "Rotating a secret immediately invalidates every token still signed "
        <> "with its old value. Don't rotate both slots at once.",
      ),
    ]),
  ])
}

fn secret_slot_label(slot: SecretSlot) -> String {
  case slot {
    Primary -> "Secret 1"
    Standby -> "Secret 2"
  }
}

fn view_secret_card(model: Model, slot: SecretSlot) -> Element(Message) {
  let #(slot_state, secret_value, is_visible) = case slot {
    Primary -> #(
      model.secret1_state,
      model.secret1_value,
      model.secret1_visible,
    )
    Standby -> #(
      model.secret2_state,
      model.secret2_value,
      model.secret2_visible,
    )
  }

  let toggle_message = case slot {
    Primary -> ToggleSecret1Visible
    Standby -> ToggleSecret2Visible
  }

  let #(slot_title, slot_purpose) = case slot {
    Primary -> #(
      "Secret 1 · Primary",
      "Signs new tokens and verifies existing ones.",
    )
    Standby -> #("Secret 2 · Standby", "Verifies existing tokens only.")
  }

  html.div([attribute.class("card")], [
    html.h2([], [html.text(slot_title)]),
    html.p([attribute.class("form-help")], [html.text(slot_purpose)]),
    view_slot_status(slot_state),
    case string.is_empty(secret_value) {
      True ->
        html.p([attribute.class("form-help")], [
          html.text(
            "No secret is stored in this slot yet. Rotate it to generate one.",
          ),
        ])
      False ->
        html.div([attribute.class("secret-display")], [
          html.code([attribute.class("secret-value")], [
            html.text(case is_visible {
              True -> secret_value
              False -> "••••••••••••••••••••••••••••••••"
            }),
          ]),
          html.button(
            [
              attribute.class("btn btn-secondary btn-sm"),
              event.on_click(toggle_message),
            ],
            [
              html.text(case is_visible {
                True -> "Hide"
                False -> "Show"
              }),
            ],
          ),
          html.button(
            [
              attribute.class("btn btn-secondary btn-sm"),
              event.on_click(CopySecret(slot)),
            ],
            [html.text("Copy")],
          ),
        ])
    },
    view_regenerate_section(slot, slot_state),
  ])
}

fn view_slot_status(state: SecretSlotState) -> Element(Message) {
  case state {
    SlotSuccess(message) ->
      html.div(
        [
          attribute.class("alert alert-success"),
          attribute.role("status"),
          attribute.aria_live("polite"),
        ],
        [
          html.span([attribute.class("alert-message")], [html.text(message)]),
        ],
      )
    SlotError(message) ->
      html.div(
        [
          attribute.class("alert alert-error"),
          attribute.role("alert"),
          attribute.aria_live("assertive"),
        ],
        [
          html.span(
            [attribute.class("alert-icon"), attribute.aria_hidden(True)],
            [html.text("!")],
          ),
          html.span([attribute.class("alert-message")], [html.text(message)]),
        ],
      )
    SlotIdle | SlotConfirming(_) | SlotSubmitting -> element.none()
  }
}

fn view_regenerate_section(
  slot: SecretSlot,
  state: SecretSlotState,
) -> Element(Message) {
  let confirmation_id = case slot {
    Primary -> "regenerate-confirm-1"
    Standby -> "regenerate-confirm-2"
  }
  case state {
    SlotConfirming(confirmation) -> {
      let matches = confirmation == "REGENERATE"
      html.div([attribute.class("regenerate-confirm")], [
        html.p([attribute.class("delete-warning")], [
          html.text(
            "Rotating this secret immediately invalidates every token signed with it.",
          ),
        ]),
        html.div([attribute.class("form-group")], [
          html.label([attribute.for(confirmation_id)], [
            html.text("Type REGENERATE to continue"),
          ]),
          html.input([
            attribute.type_("text"),
            attribute.id(confirmation_id),
            attribute.value(confirmation),
            attribute.autocomplete("off"),
            event.on_input(fn(input) {
              UpdateRegenerateConfirmation(slot, input)
            }),
          ]),
        ]),
        html.div([attribute.class("delete-actions")], [
          html.button(
            [
              attribute.class("btn btn-danger"),
              attribute.disabled(!matches),
              event.on_click(ConfirmRegenerate(slot)),
            ],
            [html.text("Rotate " <> secret_slot_label(slot))],
          ),
          html.button(
            [
              attribute.class("btn btn-secondary"),
              event.on_click(CancelRegenerate(slot)),
            ],
            [html.text("Cancel")],
          ),
        ]),
      ])
    }

    SlotSubmitting ->
      html.p([attribute.class("loading"), attribute.role("status")], [
        html.text("Rotating secret..."),
      ])

    SlotIdle | SlotSuccess(_) | SlotError(_) ->
      html.button(
        [
          attribute.class("btn btn-primary"),
          event.on_click(RequestRegenerate(slot)),
        ],
        [html.text("Rotate " <> secret_slot_label(slot))],
      )
  }
}

fn view_delete_section(model: Model) -> Element(Message) {
  html.div([attribute.class("card danger-card")], [
    html.h2([], [html.text("Danger Zone")]),
    case model.delete_state {
      DeleteHidden ->
        html.button(
          [attribute.class("btn btn-danger"), event.on_click(ShowDeleteConfirm)],
          [
            html.text("Delete Tenant"),
          ],
        )

      DeleteConfirming(confirmation) -> {
        let matches = confirmation == model.tenant_id
        html.div([attribute.class("delete-confirm")], [
          html.p([attribute.class("delete-warning")], [
            html.text(
              "This removes the tenant registration and secrets. Stored documents are not deleted.",
            ),
          ]),
          html.div([attribute.class("delete-id-row")], [
            html.p([attribute.class("delete-tenant-id")], [
              html.text(model.tenant_id),
            ]),
            html.button(
              [
                attribute.class("btn btn-secondary btn-sm"),
                event.on_click(CopyTenantId),
              ],
              [html.text("Copy ID")],
            ),
          ]),
          html.div([attribute.class("form-group")], [
            html.label([attribute.for("delete-confirmation")], [
              html.text("Type the tenant ID to confirm"),
            ]),
            html.input([
              attribute.type_("text"),
              attribute.id("delete-confirmation"),
              attribute.placeholder("Type tenant ID to confirm"),
              attribute.value(confirmation),
              event.on_input(UpdateDeleteConfirmation),
              attribute.class("delete-confirm-input"),
            ]),
          ]),
          html.div([attribute.class("delete-actions")], [
            html.button(
              [
                attribute.class("btn btn-danger"),
                attribute.disabled(!matches),
                event.on_click(ConfirmDelete),
              ],
              [html.text("Delete Tenant")],
            ),
            html.button(
              [
                attribute.class("btn btn-secondary"),
                event.on_click(HideDeleteConfirm),
              ],
              [html.text("Cancel")],
            ),
          ]),
        ])
      }

      DeleteSubmitting ->
        html.p([attribute.class("loading"), attribute.role("status")], [
          html.text("Deleting tenant..."),
        ])

      DeleteError(message) ->
        html.div([], [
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
            [
              attribute.class("btn btn-secondary"),
              event.on_click(HideDeleteConfirm),
            ],
            [html.text("Cancel")],
          ),
        ])
    },
  ])
}
