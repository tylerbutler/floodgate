//// HTTP API client for the Floodgate backend.
////
//// Uses gleam_fetch for browser HTTP requests with Lustre effects.

import gleam/dynamic/decode.{type Decoder}
import gleam/fetch
import gleam/http
import gleam/http/request
import gleam/http/response.{type Response}
import gleam/int
import gleam/javascript/promise
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/uri
import lustre/effect.{type Effect}

@external(javascript, "../floodgate_admin_ffi.mjs", "get_origin")
pub fn get_origin() -> String

/// Base URL for API requests
const api_base = "/api"

// ─────────────────────────────────────────────────────────────────────────────
// Types
// ─────────────────────────────────────────────────────────────────────────────

pub type User {
  User(id: String, email: String, display_name: String, created_at: Int)
}

pub type AuthenticationResponse {
  AuthenticationResponse(user: User, token: String)
}

pub type AuthenticationConfig {
  AuthenticationConfig(password_authentication: Bool)
}

pub type LogoutResponse {
  LogoutResponse(message: String)
}

pub type ApiError {
  NetworkError(String)
  DecodeError(String)
  ServerError(Int, String)
}

/// True when a protected call failed because the session is no longer valid.
///
/// Call sites use this to return the operator to sign-in instead of offering a
/// Retry that repeats the same 401/403 forever.
pub fn is_session_expired(error: ApiError) -> Bool {
  case error {
    ServerError(401, _) | ServerError(403, _) -> True
    ServerError(_, _) | NetworkError(_) | DecodeError(_) -> False
  }
}

/// One actionable recovery sentence per failure kind, so call sites stop
/// collapsing distinct failures into a single generic "check your connection"
/// line. Each result is a complete sentence to keep the copy translatable.
pub fn error_message(error: ApiError) -> String {
  case error {
    NetworkError(_) ->
      "Can't reach the server. Check your connection, then try again."
    DecodeError(_) ->
      "The server's response couldn't be read. Try again in a moment."
    ServerError(401, _) | ServerError(403, _) ->
      "Your session expired. Sign in again to continue."
    ServerError(404, _) -> "That item no longer exists."
    ServerError(429, _) ->
      "The server is busy right now. Wait a moment, then try again."
    ServerError(status, _) if status >= 500 ->
      "The server ran into a problem. Wait a moment, then try again."
    ServerError(_, _) -> "Something went wrong. Try again."
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Decoders
// ─────────────────────────────────────────────────────────────────────────────

fn user_decoder() -> Decoder(User) {
  use id <- decode.field("id", decode.string)
  use email <- decode.field("email", decode.string)
  use display_name <- decode.field("display_name", decode.string)
  use created_at <- decode.field("created_at", decode.int)
  decode.success(User(id:, email:, display_name:, created_at:))
}

fn authentication_response_decoder() -> Decoder(AuthenticationResponse) {
  use user <- decode.field("user", user_decoder())
  use token <- decode.field("token", decode.string)
  decode.success(AuthenticationResponse(user:, token:))
}

// ─────────────────────────────────────────────────────────────────────────────
// HTTP Helpers
// ─────────────────────────────────────────────────────────────────────────────

fn post_json(
  url: String,
  body: json.Json,
  decoder: Decoder(a),
  on_response: fn(Result(a, ApiError)) -> message,
) -> Effect(message) {
  post_json_with_token(url, body, None, decoder, on_response)
}

fn post_json_with_token(
  url: String,
  body: json.Json,
  token: Option(String),
  decoder: Decoder(a),
  on_response: fn(Result(a, ApiError)) -> message,
) -> Effect(message) {
  send_json(url, http.Post, Some(body), token, decoder, on_response)
}

fn delete_json(
  url: String,
  token: Option(String),
  decoder: Decoder(a),
  on_response: fn(Result(a, ApiError)) -> message,
) -> Effect(message) {
  send_json(url, http.Delete, None, token, decoder, on_response)
}

fn get_json(
  url: String,
  token: Option(String),
  decoder: Decoder(a),
  on_response: fn(Result(a, ApiError)) -> message,
) -> Effect(message) {
  send_json(url, http.Get, None, token, decoder, on_response)
}

/// Parse an absolute request URL without crashing on an invalid origin.
@internal
pub fn parse_request_url(
  url: String,
) -> Result(request.Request(String), ApiError) {
  request.to(url)
  |> result.map_error(fn(_) { NetworkError("Invalid request URL") })
}

fn send_json(
  url: String,
  method: http.Method,
  body: Option(json.Json),
  token: Option(String),
  decoder: Decoder(a),
  on_response: fn(Result(a, ApiError)) -> message,
) -> Effect(message) {
  effect.from(fn(dispatch) {
    case parse_request_url(get_origin() <> url) {
      Error(error) -> dispatch(on_response(Error(error)))
      Ok(request) -> {
        let request = request.set_method(request, method)
        let request = case body {
          Some(body) ->
            request
            |> request.set_body(json.to_string(body))
            |> request.set_header("content-type", "application/json")
          None -> request
        }
        let request = case token {
          Some(token) if token != "" ->
            request.set_header(request, "authorization", "Bearer " <> token)
          Some(_) | None -> request
        }

        fetch.send(request)
        |> promise.try_await(fetch.read_text_body)
        |> promise.map(fn(result) {
          let api_result = case result {
            Ok(response) -> handle_response(response, decoder)
            Error(_) -> Error(NetworkError("Request failed"))
          }
          dispatch(on_response(api_result))
        })
        Nil
      }
    }
  })
}

fn handle_response(
  response: Response(String),
  decoder: Decoder(a),
) -> Result(a, ApiError) {
  case response.status >= 200 && response.status < 300 {
    True -> {
      case json.parse(response.body, decoder) {
        Ok(data) -> Ok(data)
        Error(_) -> Error(DecodeError("Failed to parse response"))
      }
    }
    False -> Error(ServerError(response.status, response.body))
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Auth API
// ─────────────────────────────────────────────────────────────────────────────

/// Get the backend's supported authentication methods.
///
/// Password auth stays disabled unless this probe explicitly enables it.
pub fn get_authentication_configuration(
  on_response: fn(Result(AuthenticationConfig, ApiError)) -> message,
) -> Effect(message) {
  let decoder = {
    use password_authentication <- decode.field("password_auth", decode.bool)
    decode.success(AuthenticationConfig(password_authentication:))
  }

  get_json(api_base <> "/auth/config", None, decoder, on_response)
}

/// Register a new user
pub fn register(
  email: String,
  password: String,
  display_name: String,
  on_response: fn(Result(AuthenticationResponse, ApiError)) -> message,
) -> Effect(message) {
  let body =
    json.object([
      #("email", json.string(email)),
      #("password", json.string(password)),
      #("display_name", json.string(display_name)),
    ])

  post_json(
    api_base <> "/auth/register",
    body,
    authentication_response_decoder(),
    on_response,
  )
}

/// Login with email and password
pub fn login(
  email: String,
  password: String,
  on_response: fn(Result(AuthenticationResponse, ApiError)) -> message,
) -> Effect(message) {
  let body =
    json.object([
      #("email", json.string(email)),
      #("password", json.string(password)),
    ])

  post_json(
    api_base <> "/auth/login",
    body,
    authentication_response_decoder(),
    on_response,
  )
}

/// Get current user
pub fn get_me(
  token: String,
  on_response: fn(Result(User, ApiError)) -> message,
) -> Effect(message) {
  let user_wrapper_decoder = {
    use user <- decode.field("user", user_decoder())
    decode.success(user)
  }

  get_json(
    api_base <> "/auth/me",
    Some(token),
    user_wrapper_decoder,
    on_response,
  )
}

/// End the current session. An empty token means cookie authentication.
pub fn logout(
  token: String,
  on_response: fn(Result(LogoutResponse, ApiError)) -> message,
) -> Effect(message) {
  let decoder = {
    use message <- decode.field("message", decode.string)
    decode.success(LogoutResponse(message:))
  }

  post_json_with_token(
    api_base <> "/auth/logout",
    json.object([]),
    Some(token),
    decoder,
    on_response,
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// Tenant API
// ─────────────────────────────────────────────────────────────────────────────

pub type Tenant {
  Tenant(id: String, name: String)
}

/// The two signing-secret slots supported by the server.
pub type SecretSlot {
  Primary
  Standby
}

/// The server's secret-slot path segment.
pub fn secret_slot_to_path(slot: SecretSlot) -> String {
  case slot {
    Primary -> "1"
    Standby -> "2"
  }
}

pub type TenantWithSecrets {
  TenantWithSecrets(id: String, name: String, secret1: String, secret2: String)
}

pub type TenantList {
  TenantList(tenants: List(Tenant))
}

pub type RegenerateResponse {
  RegenerateResponse(secret: String)
}

pub type DeleteResponse {
  DeleteResponse(message: String)
}

fn tenant_decoder() -> Decoder(Tenant) {
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  decode.success(Tenant(id:, name:))
}

fn tenant_with_secrets_decoder() -> Decoder(TenantWithSecrets) {
  use id <- decode.field("id", decode.string)
  use name <- decode.field("name", decode.string)
  use secret1 <- decode.field("secret1", decode.string)
  use secret2 <- decode.field("secret2", decode.string)
  decode.success(TenantWithSecrets(id:, name:, secret1:, secret2:))
}

fn tenant_list_decoder() -> Decoder(TenantList) {
  use tenants <- decode.field("tenants", decode.list(tenant_decoder()))
  decode.success(TenantList(tenants:))
}

fn create_tenant_response_decoder() -> Decoder(TenantWithSecrets) {
  use tenant <- decode.field("tenant", tenant_with_secrets_decoder())
  decode.success(tenant)
}

fn regenerate_response_decoder() -> Decoder(RegenerateResponse) {
  use secret <- decode.field("secret", decode.string)
  decode.success(RegenerateResponse(secret:))
}

fn delete_response_decoder() -> Decoder(DeleteResponse) {
  use message <- decode.field("message", decode.string)
  decode.success(DeleteResponse(message:))
}

/// List all tenants
pub fn list_tenants(
  token: String,
  on_response: fn(Result(TenantList, ApiError)) -> message,
) -> Effect(message) {
  get_json(
    api_base <> "/tenants",
    Some(token),
    tenant_list_decoder(),
    on_response,
  )
}

/// Get a single tenant (no secrets)
pub fn get_tenant(
  token: String,
  tenant_id: String,
  on_response: fn(Result(TenantWithSecrets, ApiError)) -> message,
) -> Effect(message) {
  get_json(
    api_base <> "/tenants/" <> uri.percent_encode(tenant_id),
    Some(token),
    create_tenant_response_decoder(),
    on_response,
  )
}

/// Create a new tenant (returns secrets)
pub fn create_tenant(
  token: String,
  name: String,
  on_response: fn(Result(TenantWithSecrets, ApiError)) -> message,
) -> Effect(message) {
  let body = json.object([#("name", json.string(name))])

  post_json_with_token(
    api_base <> "/tenants",
    body,
    Some(token),
    create_tenant_response_decoder(),
    on_response,
  )
}

/// Regenerate the selected signing-secret slot.
pub fn regenerate_secret(
  token: String,
  tenant_id: String,
  slot: SecretSlot,
  on_response: fn(Result(RegenerateResponse, ApiError)) -> message,
) -> Effect(message) {
  let url =
    api_base
    <> "/tenants/"
    <> uri.percent_encode(tenant_id)
    <> "/secrets/"
    <> secret_slot_to_path(slot)

  post_json_with_token(
    url,
    json.object([]),
    Some(token),
    regenerate_response_decoder(),
    on_response,
  )
}

/// Delete a tenant
pub fn delete_tenant(
  token: String,
  tenant_id: String,
  on_response: fn(Result(DeleteResponse, ApiError)) -> message,
) -> Effect(message) {
  delete_json(
    api_base <> "/tenants/" <> uri.percent_encode(tenant_id),
    Some(token),
    delete_response_decoder(),
    on_response,
  )
}

// ─────────────────────────────────────────────────────────────────────────────
// Document Admin API
// ─────────────────────────────────────────────────────────────────────────────

pub type DocumentItem {
  DocumentItem(
    id: String,
    tenant_id: String,
    sequence_number: Int,
    session_alive: Bool,
  )
}

pub type DocumentListResponse {
  DocumentListResponse(documents: List(DocumentItem))
}

pub type SessionInfo {
  SessionInfo(
    current_sequence_number: Int,
    current_minimum_sequence_number: Int,
    client_count: Int,
    client_ids: List(String),
    history_size: Int,
  )
}

pub type DocumentDetailResponse {
  DocumentDetailResponse(document: DocumentItem, session: Option(SessionInfo))
}

pub type DeltaItem {
  DeltaItem(
    sequence_number: Int,
    client_id: Option(String),
    type_: String,
    reference_sequence_number: Int,
    minimum_sequence_number: Int,
    timestamp: Int,
    contents: String,
  )
}

pub type DeltaListResponse {
  DeltaListResponse(deltas: List(DeltaItem))
}

pub type SummaryItem {
  SummaryItem(
    handle: String,
    sequence_number: Int,
    tree_sha: Option(String),
    commit_sha: Option(String),
    parent_handle: Option(String),
  )
}

pub type SummaryListResponse {
  SummaryListResponse(summaries: List(SummaryItem))
}

pub type ReferenceItem {
  ReferenceItem(reference: String, sha: String)
}

pub type ReferenceListResponse {
  ReferenceListResponse(references: List(ReferenceItem))
}

pub type GitBlob {
  GitBlob(sha: String, size: Int, content: String)
}

pub type GitBlobResponse {
  GitBlobResponse(blob: GitBlob)
}

pub type GitTreeEntry {
  GitTreeEntry(path: String, mode: String, sha: String, entry_type: String)
}

pub type GitTree {
  GitTree(sha: String, tree: List(GitTreeEntry))
}

pub type GitTreeResponse {
  GitTreeResponse(tree: GitTree)
}

pub type GitCommit {
  GitCommit(
    sha: String,
    tree: String,
    parents: List(String),
    message: Option(String),
  )
}

pub type GitCommitResponse {
  GitCommitResponse(commit: GitCommit)
}

// Document decoders

fn document_item_decoder() -> Decoder(DocumentItem) {
  use id <- decode.field("id", decode.string)
  use tenant_id <- decode.field("tenant_id", decode.string)
  use sequence_number <- decode.field("sequence_number", decode.int)
  use session_alive <- decode.field("session_alive", decode.bool)
  decode.success(DocumentItem(id:, tenant_id:, sequence_number:, session_alive:))
}

fn document_list_response_decoder() -> Decoder(DocumentListResponse) {
  use documents <- decode.field(
    "documents",
    decode.list(document_item_decoder()),
  )
  decode.success(DocumentListResponse(documents:))
}

fn session_info_decoder() -> Decoder(SessionInfo) {
  use current_sequence_number <- decode.field("current_sn", decode.int)
  use current_minimum_sequence_number <- decode.field("current_msn", decode.int)
  use client_count <- decode.field("client_count", decode.int)
  use client_ids <- decode.field("client_ids", decode.list(decode.string))
  use history_size <- decode.field("history_size", decode.int)
  decode.success(SessionInfo(
    current_sequence_number:,
    current_minimum_sequence_number:,
    client_count:,
    client_ids:,
    history_size:,
  ))
}

fn document_detail_response_decoder() -> Decoder(DocumentDetailResponse) {
  use document <- decode.field("document", document_item_decoder())
  use session <- decode.field(
    "session",
    decode.optional(session_info_decoder()),
  )
  decode.success(DocumentDetailResponse(document:, session:))
}

fn delta_item_decoder() -> Decoder(DeltaItem) {
  use sequence_number <- decode.field("sequence_number", decode.int)
  use client_id <- decode.field("client_id", decode.optional(decode.string))
  use type_ <- decode.field("type", decode.string)
  use reference_sequence_number <- decode.field(
    "reference_sequence_number",
    decode.int,
  )
  use minimum_sequence_number <- decode.field(
    "minimum_sequence_number",
    decode.int,
  )
  use timestamp <- decode.field("timestamp", decode.int)
  use contents <- decode.field(
    "contents",
    decode.one_of(decode.string, [decode.success("")]),
  )
  decode.success(DeltaItem(
    sequence_number:,
    client_id:,
    type_:,
    reference_sequence_number:,
    minimum_sequence_number:,
    timestamp:,
    contents:,
  ))
}

fn delta_list_response_decoder() -> Decoder(DeltaListResponse) {
  use deltas <- decode.field("deltas", decode.list(delta_item_decoder()))
  decode.success(DeltaListResponse(deltas:))
}

fn summary_item_decoder() -> Decoder(SummaryItem) {
  use handle <- decode.field("handle", decode.string)
  use sequence_number <- decode.field("sequence_number", decode.int)
  use tree_sha <- decode.field("tree_sha", decode.optional(decode.string))
  use commit_sha <- decode.field("commit_sha", decode.optional(decode.string))
  use parent_handle <- decode.field(
    "parent_handle",
    decode.optional(decode.string),
  )
  decode.success(SummaryItem(
    handle:,
    sequence_number:,
    tree_sha:,
    commit_sha:,
    parent_handle:,
  ))
}

fn summary_list_response_decoder() -> Decoder(SummaryListResponse) {
  use summaries <- decode.field(
    "summaries",
    decode.list(summary_item_decoder()),
  )
  decode.success(SummaryListResponse(summaries:))
}

fn reference_item_decoder() -> Decoder(ReferenceItem) {
  use reference <- decode.field("ref", decode.string)
  use sha <- decode.field("sha", decode.string)
  decode.success(ReferenceItem(reference:, sha:))
}

fn reference_list_response_decoder() -> Decoder(ReferenceListResponse) {
  use references <- decode.field("refs", decode.list(reference_item_decoder()))
  decode.success(ReferenceListResponse(references:))
}

fn git_blob_decoder() -> Decoder(GitBlob) {
  use sha <- decode.field("sha", decode.string)
  use size <- decode.field("size", decode.int)
  use content <- decode.field("content", decode.string)
  decode.success(GitBlob(sha:, size:, content:))
}

fn git_blob_response_decoder() -> Decoder(GitBlobResponse) {
  use blob <- decode.field("blob", git_blob_decoder())
  decode.success(GitBlobResponse(blob:))
}

fn git_tree_entry_decoder() -> Decoder(GitTreeEntry) {
  use path <- decode.field("path", decode.string)
  use mode <- decode.field("mode", decode.string)
  use sha <- decode.field("sha", decode.string)
  use entry_type <- decode.field("type", decode.string)
  decode.success(GitTreeEntry(path:, mode:, sha:, entry_type:))
}

fn git_tree_decoder() -> Decoder(GitTree) {
  use sha <- decode.field("sha", decode.string)
  use tree <- decode.field("tree", decode.list(git_tree_entry_decoder()))
  decode.success(GitTree(sha:, tree:))
}

fn git_tree_response_decoder() -> Decoder(GitTreeResponse) {
  use tree <- decode.field("tree", git_tree_decoder())
  decode.success(GitTreeResponse(tree:))
}

fn git_commit_decoder() -> Decoder(GitCommit) {
  use sha <- decode.field("sha", decode.string)
  use tree <- decode.field("tree", decode.string)
  use parents <- decode.field("parents", decode.list(decode.string))
  use message <- decode.field("message", decode.optional(decode.string))
  decode.success(GitCommit(sha:, tree:, parents:, message:))
}

fn git_commit_response_decoder() -> Decoder(GitCommitResponse) {
  use commit <- decode.field("commit", git_commit_decoder())
  decode.success(GitCommitResponse(commit:))
}

// Document API functions

pub fn list_documents(
  token: String,
  tenant_id: String,
  on_response: fn(Result(DocumentListResponse, ApiError)) -> message,
) -> Effect(message) {
  get_json(
    api_base <> "/tenants/" <> uri.percent_encode(tenant_id) <> "/documents",
    Some(token),
    document_list_response_decoder(),
    on_response,
  )
}

pub fn get_document(
  token: String,
  tenant_id: String,
  document_id: String,
  on_response: fn(Result(DocumentDetailResponse, ApiError)) -> message,
) -> Effect(message) {
  get_json(
    api_base
      <> "/tenants/"
      <> uri.percent_encode(tenant_id)
      <> "/documents/"
      <> uri.percent_encode(document_id),
    Some(token),
    document_detail_response_decoder(),
    on_response,
  )
}

pub fn get_document_deltas(
  token: String,
  tenant_id: String,
  document_id: String,
  from: Int,
  limit: Int,
  on_response: fn(Result(DeltaListResponse, ApiError)) -> message,
) -> Effect(message) {
  get_json(
    api_base
      <> "/tenants/"
      <> uri.percent_encode(tenant_id)
      <> "/documents/"
      <> uri.percent_encode(document_id)
      <> "/deltas?from="
      <> int.to_string(from)
      <> "&limit="
      <> int.to_string(limit),
    Some(token),
    delta_list_response_decoder(),
    on_response,
  )
}

pub fn get_document_summaries(
  token: String,
  tenant_id: String,
  document_id: String,
  on_response: fn(Result(SummaryListResponse, ApiError)) -> message,
) -> Effect(message) {
  get_json(
    api_base
      <> "/tenants/"
      <> uri.percent_encode(tenant_id)
      <> "/documents/"
      <> uri.percent_encode(document_id)
      <> "/summaries",
    Some(token),
    summary_list_response_decoder(),
    on_response,
  )
}

pub fn get_document_references(
  token: String,
  tenant_id: String,
  on_response: fn(Result(ReferenceListResponse, ApiError)) -> message,
) -> Effect(message) {
  get_json(
    api_base <> "/tenants/" <> uri.percent_encode(tenant_id) <> "/refs",
    Some(token),
    reference_list_response_decoder(),
    on_response,
  )
}

pub fn get_admin_blob(
  token: String,
  tenant_id: String,
  sha: String,
  on_response: fn(Result(GitBlobResponse, ApiError)) -> message,
) -> Effect(message) {
  get_json(
    api_base
      <> "/tenants/"
      <> uri.percent_encode(tenant_id)
      <> "/git/blobs/"
      <> uri.percent_encode(sha),
    Some(token),
    git_blob_response_decoder(),
    on_response,
  )
}

pub fn get_admin_tree(
  token: String,
  tenant_id: String,
  sha: String,
  recursive: Bool,
  on_response: fn(Result(GitTreeResponse, ApiError)) -> message,
) -> Effect(message) {
  let url =
    api_base
    <> "/tenants/"
    <> uri.percent_encode(tenant_id)
    <> "/git/trees/"
    <> uri.percent_encode(sha)
    <> case recursive {
      True -> "?recursive=1"
      False -> ""
    }
  get_json(url, Some(token), git_tree_response_decoder(), on_response)
}

pub fn get_admin_commit(
  token: String,
  tenant_id: String,
  sha: String,
  on_response: fn(Result(GitCommitResponse, ApiError)) -> message,
) -> Effect(message) {
  get_json(
    api_base
      <> "/tenants/"
      <> uri.percent_encode(tenant_id)
      <> "/git/commits/"
      <> uri.percent_encode(sha),
    Some(token),
    git_commit_response_decoder(),
    on_response,
  )
}
