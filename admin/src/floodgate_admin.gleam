//// Floodgate Admin - Tenant Management UI
////
//// A Lustre-based single-page application for managing Floodgate tenants,
//// users, and document access.

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/uri.{type Uri}
import lustre
import lustre/attribute
import lustre/effect.{type Effect}
import lustre/element.{type Element}
import lustre/element/html
import lustre/event
import modem

@external(javascript, "./floodgate_admin_ffi.mjs", "take_query_param")
fn take_query_param(name: String) -> Option(String)

@external(javascript, "./floodgate_admin_ffi.mjs", "navigate_to")
fn do_navigate_to(url: String) -> Nil

@external(javascript, "./floodgate_admin_ffi.mjs", "get_current_path")
fn get_current_path() -> String

@external(javascript, "./floodgate_admin_ffi.mjs", "save_token")
fn save_token(token: String) -> Nil

@external(javascript, "./floodgate_admin_ffi.mjs", "load_token")
fn load_token() -> Option(String)

@external(javascript, "./floodgate_admin_ffi.mjs", "clear_token")
fn clear_token() -> Nil

@external(javascript, "./floodgate_admin_ffi.mjs", "set_document_title")
fn set_document_title(title: String) -> Nil

import floodgate_admin/api
import floodgate_admin/page/dashboard
import floodgate_admin/page/document_detail
import floodgate_admin/page/document_list
import floodgate_admin/page/login
import floodgate_admin/page/register
import floodgate_admin/page/tenant
import floodgate_admin/page/tenant_detail
import floodgate_admin/page/tenant_new
import floodgate_admin/router.{type Route}

// ─────────────────────────────────────────────────────────────────────────────
// Model
// ─────────────────────────────────────────────────────────────────────────────

pub type Model {
  Model(
    route: Route,
    user: Option(User),
    session_token: Option(String),
    // Logout attempts must not invalidate requests for the active session.
    authentication_revision: Int,
    session_revision: Int,
    page_revision: Int,
    password_authentication: Bool,
    login: login.Model,
    register: register.Model,
    dashboard: dashboard.Model,
    tenants: tenant.Model,
    tenant_new: tenant_new.Model,
    tenant_detail: tenant_detail.Model,
    document_list: document_list.Model,
    document_detail: document_detail.Model,
    flash_message: Option(Flash),
    /// Route the operator was on when a protected call failed with 401/403, so
    /// re-authentication can return them there instead of always the dashboard.
    return_to: Option(Route),
  )
}

pub type User {
  User(id: String, email: String, display_name: String)
}

pub type Flash {
  Success(String)
  Failure(String)
}

@internal
pub fn init(_flags: Nil) -> #(Model, Effect(Message)) {
  // Restore a bearer token when present. Floodgate also uses an HttpOnly
  // session cookie, so without a token we probe `/api/auth/me` without an
  // Authorization header and let the browser send that cookie.
  let session_token = case take_query_param("token") {
    Some(token) -> {
      save_token(token)
      Some(token)
    }
    None -> load_token()
  }
  let authentication_effect =
    api.get_me(option.unwrap(session_token, ""), MeResponse)
    |> effect.map(ApiResponse(SessionRequest(0), _))

  // Parse the initial route from the current URL path,
  // applying auth guards for protected routes
  let requested_route = case uri.parse(get_current_path()) {
    Ok(parsed_uri) -> router.parse(parsed_uri)
    Error(_) -> router.Login
  }
  let return_to = case is_protected_route(requested_route) {
    True -> Some(requested_route)
    False -> None
  }
  let initial_route = case session_token, is_protected_route(requested_route) {
    None, True -> router.Login
    Some(_), True | Some(_), False | None, False -> requested_route
  }

  let model =
    Model(
      route: initial_route,
      user: None,
      session_token: session_token,
      authentication_revision: 0,
      session_revision: 0,
      page_revision: 0,
      password_authentication: False,
      login: login.init(),
      register: register.init(),
      dashboard: dashboard.init(),
      tenants: tenant.init(),
      tenant_new: tenant_new.init(),
      tenant_detail: tenant_detail.init(""),
      document_list: document_list.init(""),
      document_detail: document_detail.init("", ""),
      flash_message: None,
      return_to: return_to,
    )

  #(
    model,
    effect.batch([
      modem.init(on_url_change),
      authentication_effect,
      api.get_authentication_configuration(AuthenticationConfigResponse),
      title_effect(initial_route),
    ]),
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// Messages
// ─────────────────────────────────────────────────────────────────────────────

pub type Message {
  OnRouteChange(Route)
  LoginMessage(login.Message)
  RegisterMessage(register.Message)
  DashboardMessage(dashboard.Message)
  TenantsMessage(tenant.Message)
  TenantNewMessage(tenant_new.Message)
  TenantDetailMessage(tenant_detail.Message)
  DocumentListMessage(document_list.Message)
  DocumentDetailMessage(document_detail.Message)
  ApiResponse(RequestScope, Response)
  AuthenticationConfigResponse(Result(api.AuthenticationConfig, api.ApiError))
  DismissFlash
  Logout
}

pub type RequestScope {
  // Session identity survives navigation; page identity changes even on A -> B -> A.
  SessionRequest(revision: Int)
  PageRequest(session_revision: Int, page_revision: Int)
}

pub type Response {
  TenantDetailEffectResponse(tenant_detail.Message)
  // Auth API responses
  LoginResponse(Result(api.AuthenticationResponse, api.ApiError))
  RegisterResponse(Result(api.AuthenticationResponse, api.ApiError))
  MeResponse(Result(api.User, api.ApiError))
  LogoutResponse(Result(api.LogoutResponse, api.ApiError))
  // Tenant API responses
  TenantsResponse(Result(api.TenantList, api.ApiError))
  DashboardTenantsResponse(Result(api.TenantList, api.ApiError))
  CreateTenantResponse(Result(api.TenantWithSecrets, api.ApiError))
  GetTenantResponse(Result(api.TenantWithSecrets, api.ApiError))
  RegenerateSecretResponse(
    api.SecretSlot,
    Result(api.RegenerateResponse, api.ApiError),
  )
  DeleteTenantResponse(Result(api.DeleteResponse, api.ApiError))
  // Document admin API responses
  DocumentListResponse(Result(api.DocumentListResponse, api.ApiError))
  DocumentDetailResponse(Result(api.DocumentDetailResponse, api.ApiError))
  DocumentDeltasResponse(Result(api.DeltaListResponse, api.ApiError))
  DocumentSummariesResponse(Result(api.SummaryListResponse, api.ApiError))
  DocumentReferencesResponse(Result(api.ReferenceListResponse, api.ApiError))
  GitBlobResponse(Result(api.GitBlobResponse, api.ApiError))
  GitTreeResponse(Result(api.GitTreeResponse, api.ApiError))
  GitCommitResponse(Result(api.GitCommitResponse, api.ApiError))
}

fn on_url_change(uri: Uri) -> Message {
  OnRouteChange(router.parse(uri))
}

// ─────────────────────────────────────────────────────────────────────────────
// Route helpers
// ─────────────────────────────────────────────────────────────────────────────

fn is_protected_route(route: Route) -> Bool {
  case route {
    router.Dashboard
    | router.Tenants
    | router.TenantNew
    | router.TenantDetail(_)
    | router.DocumentList(_)
    | router.DocumentDetail(_, _) -> True
    router.Login | router.Register | router.NotFound -> False
  }
}

/// Data to fetch when a protected route becomes active. Shared by URL changes
/// and post-authentication navigation so both paths load identically.
fn load_for_route(model: Model, token: String) -> Effect(Message) {
  let pending = case model.route {
    router.Dashboard -> api.list_tenants(token, DashboardTenantsResponse)
    router.Tenants -> api.list_tenants(token, TenantsResponse)
    router.TenantDetail(id) -> api.get_tenant(token, id, GetTenantResponse)
    router.DocumentList(_)
    | router.DocumentDetail(_, _)
    | router.Login
    | router.Register
    | router.TenantNew
    | router.NotFound -> effect.none()
  }
  effect.map(pending, ApiResponse(page_request(model), _))
}

fn page_request(model: Model) -> RequestScope {
  PageRequest(model.session_revision, model.page_revision)
}

fn is_current_request(model: Model, scope: RequestScope) -> Bool {
  case scope {
    SessionRequest(revision) -> revision == model.authentication_revision
    PageRequest(session_revision, page_revision) ->
      session_revision == model.session_revision
      && page_revision == model.page_revision
  }
}

/// Reset the page sub-model a route owns to its initial state on entry.
fn reset_page_for_route(model: Model, route: Route) -> Model {
  let model = Model(..model, page_revision: model.page_revision + 1)
  case route {
    router.Tenants -> Model(..model, route:, tenants: tenant.init())
    router.TenantNew -> Model(..model, route:, tenant_new: tenant_new.init())
    router.TenantDetail(id) ->
      Model(..model, route:, tenant_detail: tenant_detail.init(id))
    router.Dashboard ->
      Model(
        ..model,
        route:,
        dashboard: dashboard.start_loading(dashboard.init()),
      )
    router.DocumentList(tenant_id) ->
      Model(..model, route:, document_list: document_list.init(tenant_id))
    router.DocumentDetail(tenant_id, document_id) ->
      Model(
        ..model,
        route:,
        document_detail: document_detail.init(tenant_id, document_id),
      )
    router.Login | router.Register | router.NotFound -> Model(..model, route:)
  }
}

/// A per-route document title, so browser history and assistive technology get
/// a meaningful, distinct label for each SPA view.
fn page_title(route: Route) -> String {
  case route {
    router.Login -> "Sign in · Floodgate Admin"
    router.Register -> "Create account · Floodgate Admin"
    router.Dashboard -> "Dashboard · Floodgate Admin"
    router.Tenants -> "Tenants · Floodgate Admin"
    router.TenantNew -> "New tenant · Floodgate Admin"
    router.TenantDetail(id) -> "Tenant " <> id <> " · Floodgate Admin"
    router.DocumentList(_) -> "Documents · Floodgate Admin"
    router.DocumentDetail(_, document_id) ->
      "Document " <> document_id <> " · Floodgate Admin"
    router.NotFound -> "Not found · Floodgate Admin"
  }
}

fn title_effect(route: Route) -> Effect(Message) {
  effect.from(fn(_dispatch) { set_document_title(page_title(route)) })
}

/// End the session locally and return to sign-in. Clears the bearer token,
/// records the current route so re-authentication can come back to it, and
/// shows a session-expired message instead of a Retry that would 401 again.
fn expire_session(model: Model) -> #(Model, Effect(Message)) {
  clear_token()
  let return_to = case model.route {
    router.Login | router.Register -> model.return_to
    router.Dashboard
    | router.Tenants
    | router.TenantNew
    | router.TenantDetail(_)
    | router.DocumentList(_)
    | router.DocumentDetail(_, _)
    | router.NotFound -> Some(model.route)
  }
  let login_model =
    login.set_error(
      model.login,
      "Your session expired. Sign in again to continue.",
    )
  #(
    Model(
      ..model,
      user: None,
      session_token: None,
      authentication_revision: model.authentication_revision + 1,
      session_revision: model.session_revision + 1,
      route: router.Login,
      login: login_model,
      return_to: return_to,
    ),
    effect.batch([
      modem.push("/admin/login", None, None),
      title_effect(router.Login),
    ]),
  )
}

/// Route a failed protected call: expire the session on 401/403, otherwise run
/// the page-specific recovery so the operator keeps a useful, accurate message.
fn handle_error(
  model: Model,
  error: api.ApiError,
  recover: fn() -> #(Model, Effect(Message)),
) -> #(Model, Effect(Message)) {
  case api.is_session_expired(error) {
    True -> expire_session(model)
    False -> recover()
  }
}

/// Complete sign-in: adopt the session, then navigate to the intended return
/// route (or the dashboard) and load it through the shared route dispatch.
fn enter_session(
  model: Model,
  user: User,
  token: String,
) -> #(Model, Effect(Message)) {
  let target = option.unwrap(model.return_to, router.Dashboard)
  let base =
    Model(
      ..model,
      user: Some(user),
      session_token: Some(token),
      authentication_revision: model.authentication_revision + 1,
      session_revision: model.session_revision + 1,
      login: login.init(),
      register: register.init(),
      return_to: None,
    )
  let model = reset_page_for_route(base, target)
  #(
    model,
    effect.batch([
      load_for_route(model, token),
      modem.push(router.to_path(target), None, None),
      title_effect(target),
    ]),
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// Update
// ─────────────────────────────────────────────────────────────────────────────

@internal
pub fn update(model: Model, message: Message) -> #(Model, Effect(Message)) {
  case message {
    OnRouteChange(route) -> {
      let model = case model.session_token, is_protected_route(route) {
        None, True -> Model(..model, return_to: Some(route))
        _, _ -> model
      }
      // Redirect to login if not authenticated and trying to access protected route
      let route = case route {
        router.Register ->
          case model.password_authentication {
            True -> route
            False -> router.Login
          }
        router.Login | router.NotFound -> route
        router.Dashboard
        | router.Tenants
        | router.TenantNew
        | router.TenantDetail(_)
        | router.DocumentList(_)
        | router.DocumentDetail(_, _) ->
          case model.session_token {
            Some(_) -> route
            None -> router.Login
          }
      }
      let route_changed = route != model.route
      let title = title_effect(route)

      case route_changed {
        False -> #(model, title)
        True -> {
          let model = reset_page_for_route(model, route)
          let load = case model.session_token {
            Some(token) -> load_for_route(model, token)
            None -> effect.none()
          }
          #(model, effect.batch([load, title]))
        }
      }
    }

    DismissFlash -> #(Model(..model, flash_message: None), effect.none())

    LoginMessage(login.GithubLogin) -> {
      // Redirect to GitHub OAuth — full page navigation. Show progress first so
      // the click is acknowledged before the browser leaves the page.
      let login_model = login.start_github_redirect(model.login)
      #(
        Model(
          ..model,
          login: login_model,
          authentication_revision: model.authentication_revision + 1,
          session_revision: model.session_revision + 1,
        ),
        effect.from(fn(_dispatch) { do_navigate_to("/auth/github") }),
      )
    }

    LoginMessage(_) | RegisterMessage(_) if !model.password_authentication -> #(
      model,
      effect.none(),
    )

    LoginMessage(login_message) -> {
      let #(login_model, login_effect) =
        login.update(model.login, login_message)
      let effect = effect.map(login_effect, LoginMessage)

      // Check if there's a pending submission
      case login.get_pending_submit(login_model) {
        Some(data) -> {
          let model =
            Model(
              ..model,
              authentication_revision: model.authentication_revision + 1,
              session_revision: model.session_revision + 1,
            )
          // Start loading and make API call
          let login_model = login.start_loading(login_model)
          let api_effect = api.login(data.email, data.password, LoginResponse)
          #(
            Model(..model, login: login_model),
            effect.batch([
              effect,
              effect.map(api_effect, ApiResponse(
                SessionRequest(model.authentication_revision),
                _,
              )),
            ]),
          )
        }
        None -> #(Model(..model, login: login_model), effect)
      }
    }

    RegisterMessage(register_message) -> {
      let #(register_model, register_effect) =
        register.update(model.register, register_message)
      let effect = effect.map(register_effect, RegisterMessage)

      // Check if there's a pending submission
      case register.get_pending_submit(register_model) {
        Some(data) -> {
          let model =
            Model(
              ..model,
              authentication_revision: model.authentication_revision + 1,
              session_revision: model.session_revision + 1,
            )
          // Start loading and make API call
          let register_model = register.start_loading(register_model)
          let api_effect =
            api.register(
              data.email,
              data.password,
              data.display_name,
              RegisterResponse,
            )
          #(
            Model(..model, register: register_model),
            effect.batch([
              effect,
              effect.map(api_effect, ApiResponse(
                SessionRequest(model.authentication_revision),
                _,
              )),
            ]),
          )
        }
        None -> #(Model(..model, register: register_model), effect)
      }
    }

    DashboardMessage(dashboard_message) -> {
      let #(dashboard_model, dashboard_effect) =
        dashboard.update(model.dashboard, dashboard_message)
      let effect = effect.map(dashboard_effect, DashboardMessage)
      #(Model(..model, dashboard: dashboard_model), effect)
    }

    TenantsMessage(tenants_message) -> {
      let #(tenants_model, tenants_effect) =
        tenant.update(model.tenants, tenants_message)
      let mapped_effect = effect.map(tenants_effect, TenantsMessage)

      case tenants_message {
        tenant.Retry ->
          case model.session_token {
            Some(token) -> #(
              Model(..model, tenants: tenants_model),
              effect.batch([
                mapped_effect,
                api.list_tenants(token, TenantsResponse)
                  |> effect.map(ApiResponse(page_request(model), _)),
              ]),
            )
            None -> #(Model(..model, tenants: tenants_model), mapped_effect)
          }
        tenant.LoadTenants
        | tenant.TenantsLoaded(_)
        | tenant.LoadError(_)
        | tenant.UpdateSearch(_)
        | tenant.UpdateSort(_) -> #(
          Model(..model, tenants: tenants_model),
          mapped_effect,
        )
      }
    }

    TenantNewMessage(tenant_new_message) -> {
      let #(tenant_new_model, tenant_new_effect) =
        tenant_new.update(model.tenant_new, tenant_new_message)
      let mapped_effect = effect.map(tenant_new_effect, TenantNewMessage)

      case
        tenant_new.get_pending_submit(tenant_new_model),
        model.session_token
      {
        Some(name), Some(token) -> {
          let tenant_new_model = tenant_new.start_loading(tenant_new_model)
          let api_effect = api.create_tenant(token, name, CreateTenantResponse)
          #(
            Model(..model, tenant_new: tenant_new_model),
            effect.batch([
              mapped_effect,
              effect.map(api_effect, ApiResponse(page_request(model), _)),
            ]),
          )
        }
        None, None | None, Some(_) | Some(_), None -> #(
          Model(..model, tenant_new: tenant_new_model),
          mapped_effect,
        )
      }
    }

    TenantDetailMessage(detail_message) -> {
      let #(detail_model, detail_effect) =
        tenant_detail.update(model.tenant_detail, detail_message)
      let mapped_effect =
        effect.map(detail_effect, fn(message) {
          ApiResponse(page_request(model), TenantDetailEffectResponse(message))
        })

      case
        tenant_detail.get_pending_regenerate(detail_model),
        model.session_token
      {
        Some(slot), Some(token) -> {
          let detail_model =
            tenant_detail.start_regenerate_loading(detail_model, slot)
          let api_effect =
            api.regenerate_secret(
              token,
              detail_model.tenant_id,
              slot,
              fn(result) { RegenerateSecretResponse(slot, result) },
            )
          #(
            Model(..model, tenant_detail: detail_model),
            effect.batch([
              mapped_effect,
              effect.map(api_effect, ApiResponse(page_request(model), _)),
            ]),
          )
        }
        None, None | None, Some(_) | Some(_), None -> {
          case
            tenant_detail.get_pending_delete(detail_model),
            model.session_token
          {
            True, Some(token) -> {
              let detail_model =
                tenant_detail.start_delete_loading(detail_model)
              let api_effect =
                api.delete_tenant(
                  token,
                  detail_model.tenant_id,
                  DeleteTenantResponse,
                )
              #(
                Model(..model, tenant_detail: detail_model),
                effect.batch([
                  mapped_effect,
                  effect.map(api_effect, ApiResponse(page_request(model), _)),
                ]),
              )
            }
            False, None | False, Some(_) | True, None -> #(
              Model(..model, tenant_detail: detail_model),
              mapped_effect,
            )
          }
        }
      }
    }

    // The server does not implement the document/git inspector API.
    DocumentListMessage(_) | DocumentDetailMessage(_) -> #(model, effect.none())

    Logout -> {
      let model =
        Model(
          ..model,
          authentication_revision: model.authentication_revision + 1,
        )
      #(
        model,
        api.logout(option.unwrap(model.session_token, ""), LogoutResponse)
          |> effect.map(ApiResponse(
            SessionRequest(model.authentication_revision),
            _,
          )),
      )
    }

    ApiResponse(scope, response) ->
      case is_current_request(model, scope) {
        False -> #(model, effect.none())
        True -> update_response(model, response)
      }

    AuthenticationConfigResponse(Ok(configuration)) -> {
      let route = case model.route {
        router.Register ->
          case configuration.password_authentication {
            True -> router.Register
            False -> router.Login
          }
        _ -> model.route
      }
      #(
        Model(
          ..model,
          password_authentication: configuration.password_authentication,
          route: route,
        ),
        case route != model.route {
          True ->
            effect.batch([
              modem.push("/admin/login", None, None),
              title_effect(route),
            ])
          False -> effect.none()
        },
      )
    }

    AuthenticationConfigResponse(Error(error)) -> {
      let route = case model.route {
        router.Register -> router.Login
        _ -> model.route
      }
      #(
        Model(
          ..model,
          password_authentication: False,
          route: route,
          login: login.set_error(
            model.login,
            "Couldn't check authentication options. Password sign-in is unavailable. "
              <> api.error_message(error),
          ),
        ),
        case route != model.route {
          True ->
            effect.batch([
              modem.push(router.to_path(route), None, None),
              title_effect(route),
            ])
          False -> effect.none()
        },
      )
    }
  }
}

fn update_response(
  model: Model,
  response: Response,
) -> #(Model, Effect(Message)) {
  case response {
    TenantDetailEffectResponse(message) ->
      update(model, TenantDetailMessage(message))

    LoginResponse(Ok(response)) -> {
      save_token(response.token)
      let user =
        User(
          id: response.user.id,
          email: response.user.email,
          display_name: response.user.display_name,
        )
      enter_session(model, user, response.token)
    }

    LoginResponse(Error(_error)) -> {
      let login_model =
        login.set_error(
          model.login,
          "That email and password didn't match. Try again.",
        )
      #(Model(..model, login: login_model), effect.none())
    }

    RegisterResponse(Ok(response)) -> {
      save_token(response.token)
      let user =
        User(
          id: response.user.id,
          email: response.user.email,
          display_name: response.user.display_name,
        )
      enter_session(model, user, response.token)
    }

    RegisterResponse(Error(error)) -> {
      let message = case error {
        api.ServerError(409, _) ->
          "An account with that email already exists. Sign in instead."
        api.ServerError(_, _) | api.DecodeError(_) | api.NetworkError(_) ->
          api.error_message(error)
      }
      let register_model = register.set_error(model.register, message)
      #(Model(..model, register: register_model), effect.none())
    }

    MeResponse(Ok(api_user)) -> {
      let user =
        User(
          id: api_user.id,
          email: api_user.email,
          display_name: api_user.display_name,
        )
      let token = option.unwrap(model.session_token, "")
      let model = case is_protected_route(model.route) {
        True -> Model(..model, return_to: Some(model.route))
        False -> model
      }
      enter_session(model, user, token)
    }

    MeResponse(Error(error)) -> {
      // Only a genuine auth failure means the token is bad. A transient network
      // or server error should not discard a token that may still be valid.
      case api.is_session_expired(error), model.session_token {
        True, Some(_) -> expire_session(model)
        True, None -> #(model, effect.none())
        False, _ -> #(
          Model(
            ..model,
            login: login.set_error(
              model.login,
              "Couldn't check your session. " <> api.error_message(error),
            ),
          ),
          effect.none(),
        )
      }
    }

    LogoutResponse(Ok(_)) -> {
      clear_token()
      let model =
        Model(
          ..model,
          user: None,
          session_token: None,
          authentication_revision: model.authentication_revision + 1,
          session_revision: model.session_revision + 1,
          route: router.Login,
          flash_message: None,
          return_to: None,
          login: login.init(),
          register: register.init(),
        )
      #(
        model,
        effect.batch([
          modem.push("/admin/login", None, None),
          title_effect(router.Login),
        ]),
      )
    }

    LogoutResponse(Error(error)) -> #(
      Model(
        ..model,
        flash_message: Some(Failure(
          "Couldn't sign out. Your session may still be active. "
          <> api.error_message(error),
        )),
      ),
      effect.none(),
    )

    TenantsResponse(Ok(tenant_list)) -> {
      let tenant_models =
        list.map(tenant_list.tenants, fn(tenant) {
          tenant.Tenant(id: tenant.id, name: tenant.name)
        })
      let tenants_model =
        tenant.update(model.tenants, tenant.TenantsLoaded(tenant_models)).0
      #(Model(..model, tenants: tenants_model), effect.none())
    }

    TenantsResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let tenants_model =
        tenant.update(
          model.tenants,
          tenant.LoadError(
            "Couldn't load tenants. " <> api.error_message(error),
          ),
        ).0
      #(Model(..model, tenants: tenants_model), effect.none())
    }

    DashboardTenantsResponse(Ok(tenant_list)) -> {
      let tenant_models =
        list.map(tenant_list.tenants, fn(tenant) {
          dashboard.Tenant(id: tenant.id, name: tenant.name)
        })
      let dashboard_model =
        dashboard.update(
          model.dashboard,
          dashboard.TenantsLoaded(tenant_models),
        ).0
      #(Model(..model, dashboard: dashboard_model), effect.none())
    }

    DashboardTenantsResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let dashboard_model =
        dashboard.update(
          model.dashboard,
          dashboard.LoadError(
            "Couldn't load tenants. " <> api.error_message(error),
          ),
        ).0
      #(Model(..model, dashboard: dashboard_model), effect.none())
    }

    CreateTenantResponse(Ok(tenant_with_secrets)) -> {
      let detail_model =
        tenant_detail.init(tenant_with_secrets.id)
        |> tenant_detail.set_loaded_with_secrets(
          tenant_with_secrets.name,
          tenant_with_secrets.secret1,
          tenant_with_secrets.secret2,
        )
      let model =
        reset_page_for_route(model, router.TenantDetail(tenant_with_secrets.id))
      let model =
        Model(
          ..model,
          route: router.TenantDetail(tenant_with_secrets.id),
          tenant_new: tenant_new.init(),
          tenant_detail: detail_model,
          flash_message: Some(Success(
            "Tenant created. Copy both secrets before leaving this page.",
          )),
        )
      #(
        model,
        effect.batch([
          modem.push(
            router.to_path(router.TenantDetail(tenant_with_secrets.id)),
            None,
            None,
          ),
          title_effect(model.route),
        ]),
      )
    }

    CreateTenantResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let tenant_new_model =
        tenant_new.set_error(
          model.tenant_new,
          "Couldn't create the tenant. " <> api.error_message(error),
        )
      #(Model(..model, tenant_new: tenant_new_model), effect.none())
    }

    GetTenantResponse(Ok(tenant)) -> {
      let detail_model =
        tenant_detail.set_loaded(
          model.tenant_detail,
          tenant.name,
          tenant.secret1,
          tenant.secret2,
        )
      #(Model(..model, tenant_detail: detail_model), effect.none())
    }

    GetTenantResponse(Error(api.ServerError(404, _))) -> {
      let detail_model = tenant_detail.set_not_found(model.tenant_detail)
      #(Model(..model, tenant_detail: detail_model), effect.none())
    }

    GetTenantResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let detail_model =
        tenant_detail.set_error(
          model.tenant_detail,
          "Couldn't load this tenant. " <> api.error_message(error),
        )
      #(Model(..model, tenant_detail: detail_model), effect.none())
    }

    RegenerateSecretResponse(slot, Ok(response)) -> {
      let detail_model =
        tenant_detail.set_regenerate_success(
          model.tenant_detail,
          slot,
          response.secret,
        )
      #(Model(..model, tenant_detail: detail_model), effect.none())
    }

    RegenerateSecretResponse(slot, Error(error)) -> {
      use <- handle_error(model, error)
      let detail_model =
        tenant_detail.set_regenerate_error(
          model.tenant_detail,
          slot,
          "Couldn't rotate this secret. Existing tokens still work. "
            <> api.error_message(error),
        )
      #(Model(..model, tenant_detail: detail_model), effect.none())
    }

    DeleteTenantResponse(Ok(_response)) -> {
      let message =
        "Deleted tenant "
        <> model.tenant_detail.tenant_name
        <> ". Stored documents were not deleted."
      #(
        Model(..model, flash_message: Some(Success(message))),
        modem.push("/admin/tenants", None, None),
      )
    }

    DeleteTenantResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let detail_model =
        tenant_detail.set_delete_error(
          model.tenant_detail,
          "Couldn't delete this tenant. Nothing was changed. "
            <> api.error_message(error),
        )
      #(Model(..model, tenant_detail: detail_model), effect.none())
    }

    // Document list API response
    DocumentListResponse(Ok(response)) -> {
      let document_models =
        list.map(response.documents, fn(document) {
          document_list.Document(
            id: document.id,
            tenant_id: document.tenant_id,
            sequence_number: document.sequence_number,
            session_alive: document.session_alive,
          )
        })
      let document_list_model =
        document_list.update(
          model.document_list,
          document_list.DocumentsLoaded(document_models),
        ).0
      #(Model(..model, document_list: document_list_model), effect.none())
    }

    DocumentListResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let document_list_model =
        document_list.update(
          model.document_list,
          document_list.LoadError(
            "Couldn't load documents. " <> api.error_message(error),
          ),
        ).0
      #(Model(..model, document_list: document_list_model), effect.none())
    }

    // Document detail API response
    DocumentDetailResponse(Ok(response)) -> {
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.DocumentLoaded(response),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    DocumentDetailResponse(Error(api.ServerError(404, _))) -> {
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.DocumentNotFound,
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    DocumentDetailResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.DocumentLoadError(
            "Couldn't load this document. " <> api.error_message(error),
          ),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    DocumentDeltasResponse(Ok(response)) -> {
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.DeltasLoaded(response.deltas),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    DocumentDeltasResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.DeltasLoadError(api.error_message(error)),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    DocumentSummariesResponse(Ok(response)) -> {
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.SummariesLoaded(response.summaries),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    DocumentSummariesResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.SummariesLoadError(api.error_message(error)),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    DocumentReferencesResponse(Ok(response)) -> {
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.ReferencesLoaded(response.references),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    DocumentReferencesResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.ReferencesLoadError(api.error_message(error)),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    GitBlobResponse(Ok(response)) -> {
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.BlobLoaded(response.blob),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    GitBlobResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.GitLoadError(api.error_message(error)),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    GitTreeResponse(Ok(response)) -> {
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.TreeLoaded(response.tree),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    GitTreeResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.GitLoadError(api.error_message(error)),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    GitCommitResponse(Ok(response)) -> {
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.CommitLoaded(response.commit),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }

    GitCommitResponse(Error(error)) -> {
      use <- handle_error(model, error)
      let document_detail_model =
        document_detail.update(
          model.document_detail,
          document_detail.GitLoadError(api.error_message(error)),
        ).0
      #(Model(..model, document_detail: document_detail_model), effect.none())
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// View
// ─────────────────────────────────────────────────────────────────────────────

@internal
pub fn view(model: Model) -> Element(Message) {
  html.div([attribute.class("app")], [
    view_route_announcer(model.route),
    view_content(model),
  ])
}

/// Off-screen live region that names the current view. Because it stays in the
/// DOM and only its text changes, screen readers announce SPA navigation that
/// would otherwise be silent.
fn view_route_announcer(route: Route) -> Element(Message) {
  html.div(
    [
      attribute.class("sr-only"),
      attribute.role("status"),
      attribute.aria_live("polite"),
    ],
    [html.text(announce_label(route))],
  )
}

fn announce_label(route: Route) -> String {
  case route {
    router.Login -> "Sign in"
    router.Register -> "Create account"
    router.Dashboard -> "Dashboard"
    router.Tenants -> "Tenants"
    router.TenantNew -> "Create tenant"
    router.TenantDetail(_) -> "Tenant detail"
    router.DocumentList(_) -> "Documents"
    router.DocumentDetail(_, _) -> "Document detail"
    router.NotFound -> "Page not found"
  }
}

fn view_content(model: Model) -> Element(Message) {
  case model.route {
    router.Login ->
      element.map(
        login.view(model.login, model.password_authentication),
        LoginMessage,
      )

    router.Register ->
      case model.password_authentication {
        True -> element.map(register.view(model.register), RegisterMessage)
        False -> element.map(login.view(model.login, False), LoginMessage)
      }

    router.Dashboard ->
      view_authenticated_layout(
        model,
        element.map(dashboard.view(model.dashboard), DashboardMessage),
      )

    router.Tenants ->
      view_authenticated_layout(
        model,
        element.map(tenant.view(model.tenants), TenantsMessage),
      )

    router.TenantNew ->
      view_authenticated_layout(
        model,
        element.map(tenant_new.view(model.tenant_new), TenantNewMessage),
      )

    router.TenantDetail(_id) ->
      view_authenticated_layout(
        model,
        element.map(
          tenant_detail.view(model.tenant_detail),
          TenantDetailMessage,
        ),
      )

    router.DocumentList(tenant_id) | router.DocumentDetail(tenant_id, _) ->
      view_authenticated_layout(model, view_inspector_unavailable(tenant_id))

    router.NotFound -> view_not_found()
  }
}

fn view_authenticated_layout(
  model: Model,
  content: Element(Message),
) -> Element(Message) {
  html.div([attribute.class("authenticated-layout")], [
    html.a([attribute.class("skip-link"), attribute.href("#main-content")], [
      html.text("Skip to content"),
    ]),
    view_navigation(model),
    html.main([attribute.class("main-content"), attribute.id("main-content")], [
      view_flash(model.flash_message),
      content,
    ]),
  ])
}

fn view_flash(message: Option(Flash)) -> Element(Message) {
  case message {
    None -> element.none()
    Some(flash) -> {
      let #(message, style, role) = case flash {
        Success(message) -> #(message, "alert-success", "status")
        Failure(message) -> #(message, "alert-error", "alert")
      }
      html.div(
        [
          attribute.class("alert " <> style <> " app-flash"),
          attribute.role(role),
          attribute.aria_live("polite"),
        ],
        [
          html.p([attribute.class("alert-message")], [html.text(message)]),
          html.button(
            [
              attribute.class("flash-dismiss"),
              attribute.type_("button"),
              event.on_click(DismissFlash),
            ],
            [html.text("Dismiss")],
          ),
        ],
      )
    }
  }
}

fn view_navigation(model: Model) -> Element(Message) {
  let user_name = case model.user {
    Some(user) -> user.display_name
    None -> "Guest"
  }
  let dashboard_active = model.route == router.Dashboard
  let tenants_active = case model.route {
    router.Tenants
    | router.TenantNew
    | router.TenantDetail(_)
    | router.DocumentList(_)
    | router.DocumentDetail(_, _) -> True
    router.Login | router.Register | router.Dashboard | router.NotFound -> False
  }

  html.nav([attribute.class("nav"), attribute.aria_label("Primary")], [
    html.div([attribute.class("nav-brand")], [
      html.a([attribute.href("/admin/dashboard")], [
        html.span([attribute.class("brand-name")], [
          html.text("Floodgate Admin"),
        ]),
      ]),
    ]),
    html.div([attribute.class("nav-links")], [
      view_navigation_link("Dashboard", "/admin/dashboard", dashboard_active),
      view_navigation_link("Tenants", "/admin/tenants", tenants_active),
    ]),
    html.div([attribute.class("nav-user")], [
      html.p([], [html.text(user_name)]),
      html.button([attribute.type_("button"), event.on_click(Logout)], [
        html.text("Logout"),
      ]),
    ]),
  ])
}

fn view_navigation_link(
  label: String,
  path: String,
  active: Bool,
) -> Element(Message) {
  let attributes = case active {
    True -> [
      attribute.class("nav-link nav-link-active"),
      attribute.href(path),
      attribute.aria_current("page"),
    ]
    False -> [attribute.class("nav-link"), attribute.href(path)]
  }
  html.a(attributes, [html.text(label)])
}

fn view_not_found() -> Element(Message) {
  html.div([attribute.class("page not-found")], [
    html.h1([], [html.text("404 - Not Found")]),
    html.p([], [html.text("The page you're looking for doesn't exist.")]),
    html.a([attribute.href("/admin/login")], [html.text("Go to Login")]),
  ])
}

fn view_inspector_unavailable(tenant_id: String) -> Element(Message) {
  html.div([attribute.class("page empty-state card")], [
    html.h1([], [html.text("Document inspector unavailable")]),
    html.p([], [
      html.text(
        "This server does not support the document and Git inspector APIs. "
        <> "Tenant management is still available.",
      ),
    ]),
    html.a([attribute.href(router.to_path(router.TenantDetail(tenant_id)))], [
      html.text("Back to Tenant"),
    ]),
  ])
}

// ─────────────────────────────────────────────────────────────────────────────
// Main
// ─────────────────────────────────────────────────────────────────────────────

pub fn main() -> Nil {
  let app = lustre.application(init, update, view)
  let assert Ok(_) = lustre.start(app, "#app", Nil)
  Nil
}
