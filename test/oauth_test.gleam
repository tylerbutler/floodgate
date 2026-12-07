import floodgate
import floodgate/memory_store
import floodgate/oauth
import floodgate/oauth_state
import floodgate/safe_call
import floodgate/session
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/time/timestamp
import gleam/uri
import gleeunit/should
import mist

// ─────────────────────────────────────────────────────────────────────────────
// Config gating — vestibule/GitHub credentials are validated only when a
// request actually needs them (see `oauth.build_config`'s doc comment), so a
// deployment with none of these set still starts; only `/auth/github` and its
// callback report the missing variable.
// ─────────────────────────────────────────────────────────────────────────────

pub fn build_config_requires_client_id_test() -> Nil {
  oauth.build_config(oauth.GitHubConfig(
    client_id: "",
    client_secret: "secret",
    redirect_uri: "http://localhost:3000/auth/github/callback",
  ))
  |> should.equal(
    Error(oauth.ConfigMissing(variable: "FLOODGATE_GITHUB_CLIENT_ID")),
  )
}

pub fn begin_auth_does_not_redirect_without_state_acknowledgement_test() -> Nil {
  oauth.begin_auth(
    oauth.GitHubConfig(
      "client-id",
      "secret",
      "https://example.com/auth/github/callback",
    ),
    process.named_subject(oauth_state.new_name()),
    1000,
  )
  |> should.equal(
    Error(oauth.StateStoreError(oauth_state.Unavailable(safe_call.Unavailable))),
  )
}

pub fn oauth_http_overflow_is_503_and_capacity_release_preserves_pkce_test() -> Nil {
  let started = oauth_state.start_named(oauth_state.new_name()) |> should.be_ok
  let now = timestamp.system_time() |> timestamp.to_unix_seconds_and_nanoseconds
  int.range(1, 10_001, Nil, fn(_accumulator, number) {
    oauth_state.store(
      started.data,
      int.to_string(number),
      "verifier",
      now.0,
      180,
    )
    |> should.equal(Ok(Nil))
  })
  let storage = memory_store.from_name(memory_store.new_name())
  let document_session = session.from_name(session.new_name(), storage)
  let config =
    floodgate.AuthConfig(
      storage:,
      token_mint_secret: None,
      token_mint_user_id: "",
      token_mint_user_name: "",
      admin_key: "",
      local_admin_bypass: False,
      github: oauth.GitHubConfig(
        "client",
        "secret",
        "https://example.com/auth/github/callback",
      ),
      oauth_state: started.data,
      admin_github_users: None,
      admin_session_ttl_seconds: 3600,
      admin_static_directory: "",
    )
  let req =
    request.to("https://example.com/auth/github")
    |> should.be_ok
    |> request.set_body(fn() { Error(floodgate.MalformedBody) })
  let rejected =
    floodgate.rest(document_session, config, "https://example.com", req)
  rejected.status |> should.equal(503)
  response.get_header(rejected, "location") |> should.equal(Error(Nil))
  let assert mist.Bytes(body) = rejected.body
  body
  |> bytes_tree.to_bit_array
  |> bit_array.to_string
  |> should.be_ok
  |> json.parse(decode.at(["error", "code"], decode.string))
  |> should.equal(Ok("oauth_unavailable"))

  oauth_state.validate_and_consume(started.data, "1", now.0)
  |> should.equal(Ok("verifier"))
  let accepted =
    floodgate.rest(document_session, config, "https://example.com", req)
  accepted.status |> should.equal(302)
  let location = response.get_header(accepted, "location") |> should.be_ok
  let parsed = uri.parse(location) |> should.be_ok
  let assert option.Some(query) = parsed.query
  let params = uri.parse_query(query) |> should.be_ok
  list.key_find(params, "code_challenge_method") |> should.equal(Ok("S256"))
  let state = list.key_find(params, "state") |> should.be_ok
  let verifier =
    oauth_state.validate_and_consume(started.data, state, now.0) |> should.be_ok
  { verifier == "" } |> should.be_false
  oauth_state.validate_and_consume(started.data, state, now.0)
  |> should.equal(Error(Nil))
  floodgate.rest(
    document_session,
    floodgate.AuthConfig(
      ..config,
      oauth_state: process.named_subject(oauth_state.new_name()),
    ),
    "https://example.com",
    req,
  ).status
  |> should.equal(503)
}

pub fn build_config_requires_client_secret_test() -> Nil {
  oauth.build_config(oauth.GitHubConfig(
    client_id: "client-id",
    client_secret: "",
    redirect_uri: "http://localhost:3000/auth/github/callback",
  ))
  |> should.equal(
    Error(oauth.ConfigMissing(variable: "FLOODGATE_GITHUB_CLIENT_SECRET")),
  )
}

pub fn build_config_requires_redirect_uri_test() -> Nil {
  oauth.build_config(oauth.GitHubConfig(
    client_id: "client-id",
    client_secret: "secret",
    redirect_uri: "",
  ))
  |> should.equal(
    Error(oauth.ConfigMissing(variable: "FLOODGATE_GITHUB_REDIRECT_URI")),
  )
}

pub fn build_config_succeeds_with_every_value_present_test() -> Nil {
  oauth.build_config(oauth.GitHubConfig(
    client_id: "client-id",
    client_secret: "secret",
    redirect_uri: "http://localhost:3000/auth/github/callback",
  ))
  |> should.be_ok
  Nil
}

/// The first missing value wins — matching `levee_oauth/config`'s
/// `require_env` short-circuit order (client id, then secret, then redirect).
pub fn build_config_reports_the_first_missing_value_test() -> Nil {
  oauth.build_config(oauth.GitHubConfig(
    client_id: "",
    client_secret: "",
    redirect_uri: "",
  ))
  |> should.equal(
    Error(oauth.ConfigMissing(variable: "FLOODGATE_GITHUB_CLIENT_ID")),
  )
}
