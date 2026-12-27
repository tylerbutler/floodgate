import exception
import floodgate
import floodgate/auth
import floodgate/document_state
import floodgate/git
import floodgate/initial_summary
import floodgate/memory_store
import floodgate/oauth
import floodgate/session
import floodgate/store
import gleam/bit_array
import gleam/bytes_tree
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/timestamp
import gleam/uri
import gleeunit
import gleeunit/should
import glisten/socket
import glisten/socket/options
import glisten/tcp
import mist
import runtime_test_support as runtime
import signet_fluid/claims
import signet_fluid/types
import summary_fixture

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn start_registers_channel_test() -> Nil {
  let assert Ok(_) = floodgate.start("fluid", "test-jwt-secret")
  floodgate.topic_prefix |> should.equal("document:")
}

/// The readiness probe both Docker and levee's integration harness use is
/// `GET /health`, so the body has to match levee's `HealthController` exactly.
pub fn health_body_matches_levee_test() -> Nil {
  floodgate.health_body() |> should.equal("{\"status\":\"ok\"}")
}

/// `PORT` is the Docker/PaaS convention levee already honours; `FLOODGATE_PORT`
/// stays available for running alongside a levee server.
pub fn resolve_port_prefers_port_then_floodgate_port_test() -> Nil {
  floodgate.resolve_port("8080", "3001") |> should.equal(8080)
  floodgate.resolve_port("", "3001") |> should.equal(3001)
  floodgate.resolve_port("", "") |> should.equal(3000)
  floodgate.resolve_port("not-a-port", "") |> should.equal(3000)
}

pub fn http_private_header_cannot_replace_the_request_body_test() -> Nil {
  let #(document_session, config) = http_body_context()
  let req =
    body_request(http.Post, "/documents/http-body", Ok("{\"id\":\"normal\"}"))
    |> request.set_header("authorization", http_authorization("normal"))
    |> request.set_header("x-floodgate-restless-body", "{\"id\":\"injected\"}")
  floodgate.rest(document_session, config, "http://localhost", req).status
  |> should.equal(201)
  session.exists(document_session, store.topic("http-body", "normal"))
  |> should.equal(Ok(True))
  session.exists(document_session, store.topic("http-body", "injected"))
  |> should.equal(Ok(False))
}

pub fn http_restless_preserves_tunneled_auth_and_summary_test() -> Nil {
  let #(document_session, config) = http_body_context()
  let envelope =
    uri.query_to_string([
      #("method", "post"),
      #("header", "Authorization:\t" <> http_authorization("tunneled") <> "  "),
      #("header", "Content-Type:application/json"),
      #(
        "body",
        "{\"id\":\"tunneled\",\"summary\":{\"type\":\"tree\",\"entries\":[]}}",
      ),
    ])
  let req =
    body_request(http.Post, "/documents/http-body", Ok(envelope))
    |> request.set_header(
      "content-type",
      "application/x-www-form-urlencoded;restless",
    )
  floodgate.rest(document_session, config, "http://localhost", req).status
  |> should.equal(201)
  let assert Ok(Some(_)) =
    session.published_summary(
      document_session,
      store.topic("http-body", "tunneled"),
    )
  list.each(
    [
      "/documents/http-body/tunneled",
      "/documents/http-body/session/tunneled",
      "/documents/http-body/tunneled/deltas",
      "/deltas/http-body/tunneled",
      "/repos/http-body/commits?sha=tunneled",
      "/repos/http-body/git/refs",
      "/repos/http-body/git/refs/heads/tunneled",
    ],
    fn(path) {
      let req =
        body_request(
          http.Post,
          path,
          Ok(
            uri.query_to_string([
              #("method", "get"),
              #("header", "Authorization:" <> http_authorization("tunneled")),
            ]),
          ),
        )
        |> request.set_header(
          "content-type",
          "application/x-www-form-urlencoded;restless",
        )
      floodgate.rest(document_session, config, "http://localhost", req).status
      |> should.equal(200)
    },
  )
}

pub fn http_restless_requires_the_form_media_type_and_exact_marker_test() -> Nil {
  list.each(
    [
      "application/json;restless",
      "application/x-www-form-urlencoded;restless-suffix",
    ],
    fn(content_type) {
      let #(document_session, config) = http_body_context()
      let req =
        body_request(
          http.Post,
          "/documents/http-body",
          Ok("{\"id\":\"ordinary\"}"),
        )
        |> request.set_header("authorization", http_authorization("ordinary"))
        |> request.set_header("content-type", content_type)
      floodgate.rest(document_session, config, "http://localhost", req).status
      |> should.equal(201)
      session.exists(document_session, store.topic("http-body", "ordinary"))
      |> should.equal(Ok(True))
    },
  )
}

pub fn http_restless_missing_body_ignores_private_headers_test() -> Nil {
  let #(document_session, config) = http_body_context()
  let envelope =
    uri.query_to_string([
      #("method", "POST"),
      #("header", "Authorization:" <> http_authorization("no-body")),
      #("header", "x-floodgate-restless-body:{\"summary\":{\"type\":\"blob\"}}"),
    ])
  let req =
    body_request(http.Post, "/documents/http-body/no-body", Ok(envelope))
    |> request.set_header(
      "content-type",
      "application/x-www-form-urlencoded;restless",
    )
    |> request.set_header(
      "x-floodgate-restless-body",
      "{\"summary\":{\"type\":\"blob\"}}",
    )
  floodgate.rest(document_session, config, "http://localhost", req).status
  |> should.equal(201)
  session.exists(document_session, store.topic("http-body", "no-body"))
  |> should.equal(Ok(True))
  session.published_summary(
    document_session,
    store.topic("http-body", "no-body"),
  )
  |> should.equal(Ok(None))
}

pub fn http_restless_is_not_applied_outside_supported_fluid_paths_test() -> Nil {
  let #(document_session, config) = http_body_context()
  list.each(
    [
      #(http.Post, "/health", "GET", 404),
      #(http.Get, "/health", "POST", 200),
      #(http.Post, "/admin", "GET", 404),
      #(http.Post, "/api/auth/config", "GET", 404),
      #(http.Get, "/api/auth/config", "POST", 200),
      #(http.Get, "/api/tenants", "POST", 401),
      #(http.Get, "/documents/http-body/doc/unsupported", "POST", 404),
      #(http.Get, "/repos/http-body/git/unsupported", "POST", 404),
    ],
    fn(test_case) {
      let #(method, path, tunneled_method, status) = test_case
      let envelope =
        uri.query_to_string([
          #("method", tunneled_method),
          #("header", "Authorization:Bearer http-admin-key"),
        ])
      let req =
        body_request(method, path, Ok(envelope))
        |> request.set_header(
          "content-type",
          "application/x-www-form-urlencoded;restless",
        )
        |> request.map(fn(_) {
          fn() {
            // These routes must not consume the envelope at all.
            panic as "unexpected body read outside Fluid REST routes"
          }
        })
      floodgate.rest(document_session, config, "http://localhost", req).status
      |> should.equal(status)
    },
  )
}

pub fn http_body_failures_reach_every_body_consumer_without_writes_test() -> Nil {
  let #(document_session, config) = http_body_context()
  list.each(
    [
      #(Error(mist.ExcessBody), 413),
      #(Ok(<<255>>), 400),
      #(Error(mist.MalformedBody), 400),
    ],
    fn(failure) {
      let body = floodgate.decode_http_body(failure.0)
      list.each(
        [
          #(http.Post, "/documents/http-body", http_authorization("doc")),
          #(http.Post, "/documents/http-body/doc", http_authorization("doc")),
          #(http.Put, "/documents/http-body/doc", http_authorization("doc")),
          #(http.Post, "/repos/http-body/git/blobs", http_authorization("doc")),
          #(http.Post, "/repos/http-body/git/trees", http_authorization("doc")),
          #(
            http.Post,
            "/repos/http-body/git/commits",
            http_authorization("doc"),
          ),
          #(http.Post, "/repos/http-body/git/refs", http_authorization("doc")),
          #(
            http.Patch,
            "/repos/http-body/git/refs/heads/generic",
            http_authorization("doc"),
          ),
          #(http.Post, "/api/tenants", "Bearer http-admin-key"),
          #(
            http.Post,
            "/api/tenants/http-body/token-mint",
            "Bearer http-mint-key",
          ),
        ],
        fn(route) {
          let req =
            body_request(route.0, route.1, body)
            |> request.set_header("authorization", route.2)
          floodgate.rest(document_session, config, "http://localhost", req).status
          |> should.equal(failure.1)
        },
      )
      let req =
        body_request(http.Post, "/documents/http-body", body)
        |> request.set_header(
          "content-type",
          "application/x-www-form-urlencoded;restless",
        )
      floodgate.rest(document_session, config, "http://localhost", req).status
      |> should.equal(failure.1)
    },
  )
  session.cached_documents(document_session) |> should.equal(0)
  store.has_document(config.storage, store.topic("http-body", "doc"))
  |> should.equal(Ok(False))
  store.get_summary(config.storage, store.topic("http-body", "doc"))
  |> should.equal(Error(store.NotFound))
  store.list_tenants(config.storage)
  |> should.equal(Ok([store.TenantInfo("http-body", "http-body")]))
}

pub fn http_empty_body_remains_distinct_from_failed_reads_test() -> Nil {
  floodgate.decode_http_body(Ok(<<>>)) |> should.equal(Ok(""))
  floodgate.decode_http_body(Ok(<<255>>))
  |> should.equal(Error(floodgate.InvalidUtf8))
}

pub fn http_unauthorized_routes_do_not_read_documents_or_bodies_test() -> Nil {
  let #(_, config) = http_body_context()
  let storage =
    store.Backend(
      ..config.storage,
      has_document: fn(_) { panic as "unauthorized document lookup" },
      get_ops: fn(_) { panic as "unauthorized op read" },
      get_summary: fn(_) { panic as "unauthorized summary read" },
      get_ref: fn(_, _) { panic as "unauthorized ref read" },
      put_document: fn(_) { panic as "unauthorized document write" },
      put_ref: fn(_, _, _) { panic as "unauthorized ref write" },
    )
  let document_session = session.start_with_backend(storage) |> should.be_ok
  let config = floodgate.AuthConfig(..config, storage:)
  list.each(
    [
      #(http.Post, "/documents/http-body"),
      #(http.Get, "/documents/http-body/session/doc"),
      #(http.Get, "/documents/http-body/doc/deltas"),
      #(http.Get, "/deltas/http-body/doc"),
      #(http.Patch, "/repos/http-body/git/refs/heads/generic"),
    ],
    fn(route) {
      list.each([None, Some("Bearer invalid")], fn(authorization) {
        let req =
          body_request(route.0, route.1, Ok(""))
          |> request.set_body(fn() { panic as "unauthorized body read" })
        let req = case authorization {
          None -> req
          Some(header) -> request.set_header(req, "authorization", header)
        }
        floodgate.rest(document_session, config, "http://localhost", req).status
        |> should.equal(401)
      })
    },
  )
  session.cached_documents(document_session) |> should.equal(0)
}

pub fn http_authenticated_reads_preserve_results_and_storage_errors_test() -> Nil {
  let #(_, config) = http_body_context()
  list.each(
    [
      "/documents/http-body/session/doc",
      "/documents/http-body/doc/deltas",
      "/deltas/http-body/doc",
    ],
    fn(path) {
      list.each(
        [#(Ok(True), 200), #(Ok(False), 404), #(Error(Nil), 503)],
        fn(outcome) {
          let reads = process.new_subject()
          let storage =
            store.Backend(
              ..config.storage,
              has_document: fn(_) {
                process.send(reads, "exists")
                outcome.0
              },
              get_ops: fn(_) {
                process.send(reads, "ops")
                Ok([])
              },
              get_summary: fn(_) { Error(store.NotFound) },
            )
          let document_session =
            session.start_with_backend(storage) |> should.be_ok
          let config = floodgate.AuthConfig(..config, storage:)
          let req =
            body_request(http.Get, path, Ok(""))
            |> request.set_header("authorization", http_authorization("doc"))
            |> request.set_body(fn() { panic as "GET body read" })
          floodgate.rest(document_session, config, "http://localhost", req).status
          |> should.equal(outcome.1)
          process.receive(reads, 0) |> should.equal(Ok("exists"))
          case outcome.0, path {
            Ok(False), _
            | Ok(True), "/documents/http-body/doc/deltas"
            | Ok(True), "/deltas/http-body/doc"
            -> process.receive(reads, 0) |> should.equal(Ok("ops"))
            _, _ -> Nil
          }
          process.receive(reads, 0) |> should.equal(Error(Nil))
        },
      )
    },
  )
}

pub fn http_disabled_mint_does_not_lookup_tenants_or_read_bodies_test() -> Nil {
  let #(document_session, config) = http_body_context()
  let config = floodgate.AuthConfig(..config, token_mint_secret: None)
  list.each(["http-body", "unknown-tenant"], fn(tenant) {
    let req =
      body_request(
        http.Post,
        "/api/tenants/" <> tenant <> "/token-mint",
        Ok(""),
      )
      |> request.set_header("authorization", "Bearer http-mint-key")
      |> request.set_body(fn() { panic as "disabled mint body read" })
    floodgate.rest(document_session, config, "http://localhost", req).status
    |> should.equal(404)
    let storage =
      store.Backend(..config.storage, get_tenant_secrets: fn(_) {
        panic as "disabled mint tenant lookup"
      })
    floodgate.rest(
      document_session,
      floodgate.AuthConfig(..config, storage:),
      "http://localhost",
      req,
    ).status
    |> should.equal(404)
  })
}

/// Unread, delayed body bytes must not become another HTTP/1 request on Mist's
/// keep-alive connection after an auth-first response.
pub fn http_early_rejections_close_before_delayed_body_test() -> Nil {
  let ready = process.new_subject()
  // Give the existing context's memory actor and session tree an isolated
  // lifetime owner; its shutdown also releases them on assertion failures.
  let context_owner =
    process.spawn(fn() {
      process.send(ready, http_body_context())
      process.receive_forever(process.new_subject())
    })
  use <- exception.defer(fn() { stop_http_test_process(context_owner) })
  let #(document_session, config) = process.receive(ready, 1000) |> should.be_ok
  let config = floodgate.AuthConfig(..config, token_mint_secret: None)
  let dispatches = process.new_subject()
  let listening = process.new_subject()
  let listener =
    mist.new(fn(req) {
      process.send(dispatches, req.path)
      let body = fn() {
        mist.read_body(req, 4_000_000)
        |> result.map(fn(read) { read.body })
        |> floodgate.decode_http_body
      }
      floodgate.rest(
        document_session,
        config,
        "http://localhost",
        request.set_body(req, body),
      )
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(listening, port) })
    |> mist.start
    |> should.be_ok
  use <- exception.defer(fn() { stop_http_test_process(listener.pid) })
  let port = process.receive(listening, 1000) |> should.be_ok
  list.each(
    [
      #("POST", "/documents/http-body", 401),
      #("PATCH", "/repos/http-body/git/refs/heads/generic", 401),
      #("POST", "/api/tenants/http-body/token-mint", 404),
    ],
    fn(route) {
      let peer =
        connect_http_test_peer(
          charlist.from_string("127.0.0.1"),
          port,
          options.to_erl_options([
            options.Mode(options.Binary),
            options.ActiveMode(options.Passive),
            options.SendTimeout(1000),
            options.SendTimeoutClose(True),
          ]),
          1000,
        )
        |> should.be_ok
      use <- exception.defer(fn() { tcp.close(peer) |> should.be_ok })
      let delayed_body = "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n"
      let headers =
        route.0
        <> " "
        <> route.1
        <> " HTTP/1.1\r\nHost: localhost\r\nContent-Length: "
        <> int.to_string(
          bit_array.byte_size(bit_array.from_string(delayed_body)),
        )
        <> "\r\n\r\n"
      tcp.send(peer, bytes_tree.from_string(headers)) |> should.be_ok
      let early = receive_http_test_headers(peer, "", 16)
      string.starts_with(early, "HTTP/1.1 " <> int.to_string(route.2) <> " ")
      |> should.be_true
      let assert [response_headers, ..] = string.split(early, "\r\n\r\n")
      string.contains(
        "\r\n" <> string.lowercase(response_headers) <> "\r\n",
        "\r\nconnection: close\r\n",
      )
      |> should.be_true
      process.receive(dispatches, 1000) |> should.equal(Ok(route.1))
      // A successful send can race with FIN; neither it nor the header proves
      // closure. Require EOF below, never treat a receive timeout as success.
      case tcp.send(peer, bytes_tree.from_string(delayed_body)) {
        Ok(Nil) | Error(socket.Closed) | Error(socket.Econnreset) -> Nil
        other -> other |> should.equal(Ok(Nil))
      }
      receive_http_test_eof(peer, 16)
      process.receive(dispatches, 100) |> should.equal(Error(Nil))
    },
  )
}

fn receive_http_test_headers(
  peer: socket.Socket,
  received: String,
  remaining: Int,
) -> String {
  case string.contains(received, "\r\n\r\n") {
    True -> received
    False -> {
      { remaining > 0 } |> should.be_true
      let bytes = tcp.receive_timeout(peer, 0, 1000) |> should.be_ok
      let chunk = bit_array.to_string(bytes) |> should.be_ok
      receive_http_test_headers(peer, received <> chunk, remaining - 1)
    }
  }
}

fn receive_http_test_eof(peer: socket.Socket, remaining: Int) -> Nil {
  { remaining > 0 } |> should.be_true
  case tcp.receive_timeout(peer, 0, 1000) {
    // The early response body can arrive separately from its headers.
    Ok(_) -> receive_http_test_eof(peer, remaining - 1)
    outcome -> outcome |> should.equal(Error(socket.Closed))
  }
}

fn stop_http_test_process(pid: process.Pid) -> Nil {
  process.unlink(pid)
  process.send_abnormal_exit(pid, atom.create("shutdown"))
  runtime.await(fn() { !process.is_alive(pid) }, 300)
}

// glisten 9.0.1 supplies typed send/receive/close, but no client connect.
// Use its opaque socket and converted options, not Gleam constructor tuples.
// Fixed valid loopback input: OTP's {ok, Socket}/{error, inet:posix() | timeout}
// match Result and SocketReason; invalid arguments remain process failures.
@external(erlang, "gen_tcp", "connect")
fn connect_http_test_peer(
  address: charlist.Charlist,
  port: Int,
  options: List(options.ErlangTcpOption),
  timeout: Int,
) -> Result(socket.Socket, socket.SocketReason)

pub fn http_enabled_mint_preserves_auth_and_storage_results_test() -> Nil {
  let #(document_session, config) = http_body_context()
  list.each(
    [
      #("http-body", "Bearer http-mint-key", 200),
      #("unknown-tenant", "Bearer http-mint-key", 401),
      #("http-body", "Bearer wrong-mint-key", 401),
    ],
    fn(test_case) {
      let req =
        body_request(
          http.Post,
          "/api/tenants/" <> test_case.0 <> "/token-mint",
          Ok("{\"documentId\":\"doc\"}"),
        )
        |> request.set_header("authorization", test_case.1)
      let req = case test_case.2 {
        200 -> req
        _ -> request.set_body(req, fn() { panic as "rejected mint body read" })
      }
      floodgate.rest(document_session, config, "http://localhost", req).status
      |> should.equal(test_case.2)
    },
  )
  let storage =
    store.Backend(..config.storage, get_tenant_secrets: fn(_) {
      Error(store.Unavailable)
    })
  let req =
    body_request(http.Post, "/api/tenants/http-body/token-mint", Ok(""))
    |> request.set_header("authorization", "Bearer http-mint-key")
    |> request.set_body(fn() { panic as "unavailable mint body read" })
  floodgate.rest(
    document_session,
    floodgate.AuthConfig(..config, storage:),
    "http://localhost",
    req,
  ).status
  |> should.equal(503)
}

pub fn http_authenticated_ref_patch_preserves_writes_and_errors_test() -> Nil {
  let #(document_session, config) = http_body_context()
  let assert Ok(True) =
    store.create_ref(config.storage, "http-body", "refs/tags/generic", "before")
  let req =
    body_request(
      http.Patch,
      "/repos/http-body/git/refs/tags/generic",
      Ok("{\"sha\":\"after\"}"),
    )
    |> request.set_header("authorization", http_authorization("doc"))
  floodgate.rest(document_session, config, "http://localhost", req).status
  |> should.equal(200)
  store.get_ref(config.storage, "http-body", "refs/tags/generic")
  |> should.equal(Ok("after"))
  let storage =
    store.Backend(..config.storage, put_ref: fn(_, _, _) { Error(Nil) })
  let document_session = session.start_with_backend(storage) |> should.be_ok
  floodgate.rest(
    document_session,
    floodgate.AuthConfig(..config, storage:),
    "http://localhost",
    req,
  ).status
  |> should.equal(503)
}

fn body_request(
  method: http.Method,
  path: String,
  body: Result(String, floodgate.BodyReadError),
) -> request.Request(floodgate.HttpBody) {
  let assert Ok(req) = request.to("http://localhost" <> path)
  req
  |> request.set_method(method)
  |> request.set_body(fn() { body })
}

fn http_body_context() -> #(session.Session, floodgate.AuthConfig) {
  let backend = memory_store.new() |> should.be_ok
  let assert Ok(Nil) =
    store.ensure_startup_tenant(backend, "http-body", "http-secret")
  let document_session = session.start_with_backend(backend) |> should.be_ok
  #(
    document_session,
    floodgate.AuthConfig(
      storage: backend,
      token_mint_secret: Some("http-mint-key"),
      token_mint_user_id: "http-user",
      token_mint_user_name: "HTTP user",
      admin_key: "http-admin-key",
      local_admin_bypass: False,
      github: oauth.GitHubConfig("", "", ""),
      oauth_state: process.new_subject(),
      admin_github_users: None,
      admin_session_ttl_seconds: 3600,
      admin_static_directory: "priv/http-body-test-no-admin",
    ),
  )
}

fn http_authorization(document_id: String) -> String {
  let now =
    timestamp.system_time()
    |> timestamp.to_unix_seconds_and_nanoseconds
  let token =
    auth.mint_token(
      "http-body",
      document_id,
      ["doc:read", "doc:write", "summary:read", "summary:write"],
      "http-user",
      "http-secret",
      now.0,
      3600,
    )
  let credentials =
    bit_array.from_string("http-body:" <> token)
    |> bit_array.base64_encode(True)
  "Basic " <> credentials
}

// ─────────────────────────────────────────────────────────────────────────────
// Levee REST parity — see docs/adr/009-floodgate-standalone-repo.md
// ─────────────────────────────────────────────────────────────────────────────

/// Levee's `DocumentController.create/2` uses `params["id"] || generate/0`, so
/// `POST /documents/:tenant` must create the document the caller asked for.
pub fn requested_document_id_honours_body_id_test() -> Nil {
  floodgate.requested_document_id("{\"id\":\"my-doc\"}")
  |> should.equal(Some("my-doc"))
  floodgate.requested_document_id("{}") |> should.equal(None)
  floodgate.requested_document_id("") |> should.equal(None)
  // An empty id is not a usable document id — fall back to generating one.
  floodgate.requested_document_id("{\"id\":\"\"}") |> should.equal(None)
}

/// Messages mirror levee's `Plugs.Auth.error_response/1`. Statuses do not:
/// every rejection stays 401 to preserve the Routerlicious contract, where 401
/// means "refresh the token and retry" and 403 is fatal. Levee answers 403 for
/// wrong tenant/document and missing scopes. Deliberate — see ADR-009.
pub fn auth_error_response_matches_levee_test() -> Nil {
  floodgate.auth_error_status(auth.MissingAuthorization) |> should.equal(401)
  floodgate.auth_error_message(auth.MissingAuthorization)
  |> should.equal("Missing Authorization header")

  floodgate.auth_error_status(auth.BadFormat) |> should.equal(401)
  floodgate.auth_error_message(auth.BadFormat)
  |> string.contains("Invalid Authorization header format")
  |> should.be_true

  floodgate.auth_error_status(auth.BadSignature) |> should.equal(401)

  floodgate.auth_error_status(auth.BadClaims(claims.TokenExpired(1, 2)))
  |> should.equal(401)
  floodgate.auth_error_message(auth.BadClaims(claims.TokenExpired(1, 2)))
  |> string.contains("expired")
  |> should.be_true

  // Levee answers 403 for these; floodgate stays 401 so the official driver
  // can refresh and retry rather than treating the rejection as fatal.
  floodgate.auth_error_status(
    auth.BadClaims(claims.MissingScope(types.DocWrite, [])),
  )
  |> should.equal(401)
  floodgate.auth_error_message(
    auth.BadClaims(claims.MissingScope(types.DocWrite, [])),
  )
  |> string.contains("scope")
  |> should.be_true

  floodgate.auth_error_status(auth.BadClaims(claims.DocumentMismatch("a", "b")))
  |> should.equal(401)
  floodgate.auth_error_status(auth.BadClaims(claims.TenantMismatch("a", "b")))
  |> should.equal(401)
}

/// An unregistered tenant is its own `auth.AuthError` variant (not a token
/// claims mismatch — no token has been parsed yet), but stays on the same 401
/// contract as every other rejection.
pub fn unknown_tenant_error_matches_401_contract_test() -> Nil {
  floodgate.auth_error_status(auth.UnknownTenant("ghost-tenant"))
  |> should.equal(401)
  floodgate.auth_error_message(auth.UnknownTenant("ghost-tenant"))
  |> should.equal("Unknown tenant 'ghost-tenant'")
}

/// `GET /deltas/{tenant}/{doc}` must pick the same dialect Undertow's
/// `IsRouterliciousDeltaFetch` does: bare array for Routerlicious (Basic
/// auth, or `fetchReason` present, or both), Levee's `{"value": [...]}`
/// envelope otherwise. See `is_routerlicious_delta_fetch`'s doc comment for
/// the full rationale.
pub fn is_routerlicious_delta_fetch_matches_undertow_dialect_test() -> Nil {
  // Levee: bearer auth, no fetchReason -> not Routerlicious (gets the envelope).
  floodgate.is_routerlicious_delta_fetch(Some("Bearer test-token"), [])
  |> should.be_false

  // Historical Routerlicious: Basic auth, no fetchReason -> bare array.
  floodgate.is_routerlicious_delta_fetch(Some("Basic dXNlcjpqd3Q="), [])
  |> should.be_true

  // Modern Routerlicious: Basic auth + fetchReason -> bare array.
  floodgate.is_routerlicious_delta_fetch(Some("Basic dXNlcjpqd3Q="), [
    #("fetchReason", "PostDocumentOpen_fetch"),
  ])
  |> should.be_true

  // fetchReason alone, even over bearer auth, is still a Routerlicious
  // marker -> bare array.
  floodgate.is_routerlicious_delta_fetch(Some("Bearer test-token"), [
    #("fetchReason", "PostDocumentOpen_fetch"),
  ])
  |> should.be_true

  // No Authorization header at all (should not happen post-`authorize_read`,
  // but the helper must not crash) -> defaults to the Levee envelope.
  floodgate.is_routerlicious_delta_fetch(None, [])
  |> should.be_false

  // The scheme check is case-insensitive, matching how ASP.NET Core /
  // Routerlicious drivers may format the header.
  floodgate.is_routerlicious_delta_fetch(Some("BASIC dXNlcjpqd3Q="), [])
  |> should.be_true
}

// ─────────────────────────────────────────────────────────────────────────────
// Tenant admin API — response shapes must match the Lustre UI's decoders in
// admin/src/floodgate_admin/api.gleam exactly.
// ─────────────────────────────────────────────────────────────────────────────

/// `{id, name}` — `api.gleam`'s `tenant_decoder`. No secrets, ever.
pub fn tenant_info_to_json_matches_admin_ui_decoder_shape_test() -> Nil {
  floodgate.tenant_info_to_json(store.TenantInfo(id: "t-1", name: "Acme"))
  |> json.to_string
  |> should.equal("{\"id\":\"t-1\",\"name\":\"Acme\"}")
}

/// `{id, name, secret1, secret2}` — `api.gleam`'s
/// `tenant_with_secrets_decoder`, used by both create and show.
pub fn tenant_with_secrets_to_json_matches_admin_ui_decoder_shape_test() -> Nil {
  floodgate.tenant_with_secrets_to_json(store.TenantWithSecrets(
    id: "t-1",
    name: "Acme",
    secret1: "s1",
    secret2: "s2",
  ))
  |> json.to_string
  |> should.equal(
    "{\"id\":\"t-1\",\"name\":\"Acme\",\"secret1\":\"s1\",\"secret2\":\"s2\"}",
  )
}

pub fn decode_tenant_name_requires_name_field_test() -> Nil {
  floodgate.decode_tenant_name("{\"name\":\"Acme\"}")
  |> should.equal(Ok("Acme"))
  floodgate.decode_tenant_name("{}") |> should.equal(Error(Nil))
  floodgate.decode_tenant_name("not json") |> should.equal(Error(Nil))
}

/// Only `"1"` and `"2"` are valid slots — matching levee's
/// `Integer.parse/1` guard, which also rejects `"01"` and out-of-range values.
pub fn parse_tenant_slot_accepts_only_one_or_two_test() -> Nil {
  floodgate.parse_tenant_slot("1") |> should.equal(Ok(store.Slot1))
  floodgate.parse_tenant_slot("2") |> should.equal(Ok(store.Slot2))
  floodgate.parse_tenant_slot("3") |> should.equal(Error(Nil))
  floodgate.parse_tenant_slot("0") |> should.equal(Error(Nil))
  floodgate.parse_tenant_slot("01") |> should.equal(Error(Nil))
  floodgate.parse_tenant_slot("") |> should.equal(Error(Nil))
}

// ─────────────────────────────────────────────────────────────────────────────
// Startup tenant compatibility, through the real `start_with_backend` path —
// see `tenant_store_test.gleam` for the lower-level `store.ensure_startup_tenant`
// contract this exercises.
// ─────────────────────────────────────────────────────────────────────────────

/// `FLOODGATE_TENANT_ID`/`FLOODGATE_JWT_SECRET` keep authorizing existing
/// deployments unchanged: the configured tenant is registered with `secret1`
/// equal to the configured secret, and both secret slots resolve through the
/// same tenant store the admin API reads and writes.
pub fn start_with_backend_seeds_the_configured_tenant_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let assert Ok(_) =
    floodgate.start_with_backend("fluid", "test-jwt-secret", backend)

  { store.tenant_exists(backend, "fluid") |> should.be_ok } |> should.be_true
  let assert Ok(#(secret1, _secret2)) =
    store.get_tenant_secrets(backend, "fluid")
  secret1 |> should.equal("test-jwt-secret")
}

/// A second `start_with_backend` against the *same* backend — the shape of a
/// process restart against persistent shelf storage — must not roll back a
/// secret the admin API already rotated for the seeded tenant.
pub fn startup_tenant_storage_failure_returns_error_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let unavailable =
    store.Backend(..backend, tenant_exists: fn(_) { Error(Nil) })
  let assert Error(_) =
    floodgate.start_with_backend("startup-unavailable", "secret", unavailable)
  Nil
}

pub fn start_with_backend_does_not_reset_a_rotated_startup_secret_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let assert Ok(_) =
    floodgate.start_with_backend("fluid", "test-jwt-secret", backend)

  let assert Ok(rotated_secret2) =
    store.regenerate_tenant_secret(backend, "fluid", store.Slot2)

  let assert Ok(_) =
    floodgate.start_with_backend("fluid", "test-jwt-secret", backend)
  store.get_tenant_secrets(backend, "fluid")
  |> should.equal(Ok(#("test-jwt-secret", rotated_secret2)))
}

pub fn standalone_storage_backend_selection_test() -> Nil {
  let assert Ok(_) = floodgate.backend_from_name("ets")
  let assert Ok(_) = floodgate.backend_from_name("shelf")
  let assert Ok(_) = floodgate.backend_from_name("memory")
  floodgate.backend_from_name("postgres")
  |> should.equal(Error(floodgate.UnsupportedStorageBackend("postgres")))
}

pub fn session_sequences_per_document_test() -> Nil {
  let document_session = {
    session.start() |> should.be_ok
  }
  {
    session.join(document_session, "document:t:seqbasic", "c1") |> should.be_ok
  }
  |> should.be_false
  {
    session.join(document_session, "document:t:seqbasic", "c2") |> should.be_ok
  }
  |> should.be_true
  let assert session.Assigned(1, _) = {
    session.submit(document_session, "document:t:seqbasic", "c1", 1, 0, "a")
    |> should.be_ok
  }
  let assert session.Assigned(2, _) = {
    session.submit(document_session, "document:t:seqbasic", "c1", 2, 0, "b")
    |> should.be_ok
  }
  Nil
}

pub fn session_create_marks_document_existing_without_audience_client_test() -> Nil {
  let document_session = {
    session.start() |> should.be_ok
  }
  { session.create(document_session, "document:t:created") |> should.be_ok }
  |> should.be_false
  session.clients(document_session, "document:t:created")
  |> should.equal(Ok([]))
  { session.join(document_session, "document:t:created", "c1") |> should.be_ok }
  |> should.be_true
  session.clients(document_session, "document:t:created")
  |> should.equal(Ok(["c1"]))
}

pub fn supervised_session_restarts_and_rehydrates_test() -> Nil {
  let topic = "document:fluid:supervised-restart"
  // The backend outlives the session actor, which is what makes a restart
  // recoverable: `docs` is in-memory only and rebuilt from persisted ops.
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let assert Ok(#(_channels, document_session)) =
    floodgate.start_with_backend("fluid", "test-jwt-secret", backend)

  { session.create(document_session, topic) |> should.be_ok } |> should.be_false
  let session.Joined(_, _, _, _) = {
    session.join_sequenced(document_session, topic, "c1", "{}", 1000)
    |> should.be_ok
  }
  let before = {
    session.sequence_number(document_session, topic) |> should.be_ok
  }
  before |> should.not_equal(0)

  // Kill it the way a real crash would, and confirm the supervisor brings it
  // back under the same registered name.
  let assert Ok(pid) = session.owner(document_session)
  process.kill(pid)
  let assert Ok(restarted_pid) = await_restart(document_session, pid, 100)
  { restarted_pid == pid } |> should.be_false

  // The handle still resolves — it holds the name, not the dead Subject — and
  // the sequence state comes back from storage rather than restarting at 0.
  { session.exists(document_session, topic) |> should.be_ok } |> should.be_true
  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(before)
}

pub fn document_crash_closes_unmatched_durable_joins_test() -> Nil {
  let topic = "document:fluid:membership-recovery"
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  let assert session.Joined(_, 1, _, join_c1) = {
    session.join_sequenced(
      document_session,
      topic,
      "c1",
      "{\"clientId\":\"c1\"}",
      1000,
    )
    |> should.be_ok
  }
  let assert session.Joined(_, 2, _, join_c2) = {
    session.join_sequenced(
      document_session,
      topic,
      "c2",
      "{\"clientId\":\"c2\"}",
      2000,
    )
    |> should.be_ok
  }

  let assert Ok(pid) = session.document_owner(document_session, topic)
  process.kill(pid)

  let assert session.Connected(
    True,
    [],
    initial_ops,
    "",
    0,
    5,
    recovery,
    session.Writer(join_c3_sequence_number, join_c3_message),
  ) = {
    session.connect(
      document_session,
      topic,
      "c3",
      session.Write,
      "{\"mode\":\"write\"}",
      "{\"clientId\":\"c3\"}",
      3000,
    )
    |> should.be_ok
  }
  let join_c3 = #(join_c3_sequence_number, join_c3_message)

  recovery |> list.map(fn(op) { op.0 }) |> should.equal([3, 4])
  let assert [#(_, leave_c1), #(_, leave_c2)] = recovery
  leave_c1 |> string.contains("\"type\":\"leave\"") |> should.be_true
  leave_c1 |> string.contains("\\\"c1\\\"") |> should.be_true
  leave_c2 |> string.contains("\\\"c2\\\"") |> should.be_true
  initial_ops
  |> should.equal([
    #(1, join_c1),
    #(2, join_c2),
    ..list.append(recovery, [join_c3])
  ])
  session.clients(document_session, topic) |> should.equal(Ok(["c3"]))
  { session.since(document_session, topic, 0) |> should.be_ok }
  |> should.equal(initial_ops)

  let assert Ok(restarted_pid) = session.document_owner(document_session, topic)
  process.kill(restarted_pid)
  let assert session.Connected(
    _,
    _,
    _,
    _,
    _,
    7,
    second_recovery,
    session.Writer(_, _),
  ) = {
    session.connect(
      document_session,
      topic,
      "c4",
      session.Write,
      "{\"mode\":\"write\"}",
      "{\"clientId\":\"c4\"}",
      4000,
    )
    |> should.be_ok
  }
  list.length(second_recovery) |> should.equal(1)
  let assert [#(6, leave_c3)] = second_recovery
  leave_c3 |> string.contains("\\\"c3\\\"") |> should.be_true
}

pub fn read_connect_repairs_unmatched_durable_joins_test() -> Nil {
  let topic = "document:fluid:read-membership-recovery"
  let document_session = {
    session.start() |> should.be_ok
  }
  let assert session.Joined(_, 1, _, join_writer) = {
    session.join_sequenced(
      document_session,
      topic,
      "writer",
      "{\"clientId\":\"writer\"}",
      1000,
    )
    |> should.be_ok
  }
  let assert Ok(pid) = session.document_owner(document_session, topic)
  process.kill(pid)

  let assert session.Connected(
    True,
    [],
    initial_ops,
    "",
    0,
    2,
    [#(2, leave_writer)],
    session.Reader,
  ) = {
    session.connect(
      document_session,
      topic,
      "reader",
      session.Read,
      "{\"mode\":\"read\"}",
      "{}",
      2000,
    )
    |> should.be_ok
  }
  leave_writer |> string.contains("\\\"writer\\\"") |> should.be_true
  initial_ops |> should.equal([#(1, join_writer), #(2, leave_writer)])
  session.clients(document_session, topic) |> should.equal(Ok(["reader"]))
}

/// The published head lives only in the document's summary pointer. Reads
/// derive `refs/heads/<document>` from it, so there is no stored ref to repair.
pub fn published_head_is_never_stored_as_a_ref_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let tenant = "ref-derived"
  let document_id = "doc"
  let topic = store.topic(tenant, document_id)
  let tree = summary_fixture.tree(backend, topic, "head")
  let sha = summary_fixture.commit(backend, topic, tree, [], "head")
  let assert Ok(Nil) = store.put_summary(backend, topic, sha, 5)

  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  session.published_summary(document_session, topic)
  |> should.equal(Ok(Some(#(sha, 5))))
  { session.join(document_session, topic, "reader") |> should.be_ok }
  |> should.be_true
  git.get_ref(backend, tenant, git.summary_ref(document_id))
  |> should.equal(Error(store.NotFound))
}

/// Recovery never writes the refs table. A row stored under a document head
/// before the document existed stays as it is, and the head read uses the
/// pointer instead of that row.
pub fn storage_only_rehydrate_does_not_write_an_existing_ref_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let tenant = "ref-keep"
  let document_id = "doc"
  let topic = "document:" <> tenant <> ":" <> document_id

  let assert Ok(Nil) =
    git.put_ref(
      backend,
      tenant,
      git.summary_ref(document_id),
      "client-chosen-sha",
    )
  let tree = summary_fixture.tree(backend, topic, "read-only")
  let sha = summary_fixture.commit(backend, topic, tree, [], "read-only")
  let assert Ok(Nil) = store.put_summary(backend, topic, sha, 5)

  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(5)
  session.published_summary(document_session, topic)
  |> should.equal(Ok(Some(#(sha, 5))))
  git.get_ref(backend, tenant, git.summary_ref(document_id))
  |> should.equal(Ok("client-chosen-sha"))
}

/// `initialMessages` is served from a per-document op history that used to be
/// unbounded and extended with `list.append` — a leak that also copied the whole
/// list on every op. It is now newest-first and capped at 1000, matching levee's
/// `@max_history_size`, and reversed on the way out. This pins both halves: the
/// cap, and the order clients actually need.
pub fn initial_messages_are_capped_and_oldest_first_test() -> Nil {
  let topic = "document:t:history-cap"
  let document_session = {
    session.start() |> should.be_ok
  }
  { session.join(document_session, topic, "c1") |> should.be_ok }
  |> should.be_false

  submit_ops(document_session, topic, 1, 1005)

  let session.Connected(_, _, initial_ops, _, _, _, _, _) = {
    session.connect(document_session, topic, "c2", session.Read, "{}", "{}", 0)
    |> should.be_ok
  }

  list.length(initial_ops) |> should.equal(1000)
  // The newest 1000 of 1005, oldest first: sequence numbers 6 through 1005.
  let assert [oldest, ..] = initial_ops
  oldest.0 |> should.equal(6)
  let assert Ok(newest) = list.last(initial_ops)
  newest.0 |> should.equal(1005)
}

fn submit_ops(
  document_session: session.Session,
  topic: String,
  client_sequence_number: Int,
  through: Int,
) -> Nil {
  case client_sequence_number > through {
    True -> Nil
    False -> {
      let assert session.Assigned(_, _) = {
        session.submit(
          document_session,
          topic,
          "c1",
          client_sequence_number,
          0,
          "op-" <> int.to_string(client_sequence_number),
        )
        |> should.be_ok
      }
      submit_ops(document_session, topic, client_sequence_number + 1, through)
    }
  }
}

/// `docs` is a cache over storage, but nothing ever dropped from it: a server
/// that had seen a million documents held a million of them, each with up to
/// 1000 ops of history. The sweep evicts the ones with no connected client, and
/// `doc/3` rebuilds them — the same path a supervised restart takes, which is
/// what makes eviction safe rather than lossy.
pub fn idle_documents_are_evicted_and_rehydrate_test() -> Nil {
  let topic = "document:fluid:idle-evict"
  // Sweeps every 50 ms, evicting anything untouched for 100 ms. Read once at
  // start, so restoring the variable straight away leaves other tests on the
  // 5 minute default.
  setenv("FLOODGATE_DOC_IDLE_MS", "100")
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  setenv("FLOODGATE_DOC_IDLE_MS", "")

  let session.Joined(_, _, _, _) = {
    session.join_sequenced(document_session, topic, "c1", "{}", 1000)
    |> should.be_ok
  }
  let before = {
    session.sequence_number(document_session, topic) |> should.be_ok
  }
  session.cached_documents(document_session) |> should.equal(1)

  // A document with a connected client is never evicted, however idle.
  process.sleep(250)
  session.cached_documents(document_session) |> should.equal(1)

  let session.Left(_, _, _) = {
    session.leave_sequenced(document_session, topic, "c1", 2000) |> should.be_ok
  }
  process.sleep(250)
  session.cached_documents(document_session) |> should.equal(0)

  // Evicting it lost nothing: the numbering comes back from persisted ops.
  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(before + 1)
}

@external(erlang, "floodgate_ffi", "setenv")
fn setenv(name: String, value: String) -> Nil

/// Poll until the session's name resolves to a pid other than `dead`.
fn await_restart(
  document_session: session.Session,
  dead: process.Pid,
  attempts: Int,
) -> Result(process.Pid, Nil) {
  case attempts <= 0 {
    True -> Error(Nil)
    False ->
      case session.owner(document_session) {
        Ok(pid) if pid != dead -> Ok(pid)
        Ok(_) | Error(_) -> {
          process.sleep(10)
          await_restart(document_session, dead, attempts - 1)
        }
      }
  }
}

pub fn session_create_persists_document_existence_test() -> Nil {
  let topic = "document:t:persist-created"
  // Shared backend: a fresh session over the same store sees the document.
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let first_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  { session.create(first_session, topic) |> should.be_ok } |> should.be_false
  { session.exists(first_session, topic) |> should.be_ok } |> should.be_true

  let second_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  { session.exists(second_session, topic) |> should.be_ok } |> should.be_true
  { session.create(second_session, topic) |> should.be_ok } |> should.be_true
}

pub fn initialized_document_starts_at_summary_checkpoint_test() -> Nil {
  let topic = "document:t:initialized-checkpoint"
  // A shared backend outlives the session actor: a fresh session over the same
  // storage still sees the persisted summary checkpoint.
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  let tree = summary_fixture.tree(backend, topic, "checkpoint")
  let sha = summary_fixture.commit(backend, topic, tree, [], "checkpoint")

  {
    session.create_initialized(document_session, topic, fn() {
      Ok(Some(#(sha, 7)))
    })
    |> should.be_ok
  }
  |> should.equal(session.Created)
  session.summary(document_session, topic)
  |> should.equal(Ok(#(sha, 7)))
  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(7)

  let restarted = {
    session.start_with_backend(backend) |> should.be_ok
  }
  session.summary(restarted, topic) |> should.equal(Ok(#(sha, 7)))
  { session.sequence_number(restarted, topic) |> should.be_ok }
  |> should.equal(7)
  let assert session.Joined(True, 8, 7, _) = {
    session.join_sequenced(restarted, topic, "c1", "{}", 1000) |> should.be_ok
  }
  Nil
}

pub fn duplicate_initialized_document_preserves_existing_state_test() -> Nil {
  let topic = "document:t:duplicate-initialized"
  let document_session = {
    session.start() |> should.be_ok
  }

  {
    session.create_initialized(document_session, topic, fn() {
      Ok(Some(#("original-summary", 4)))
    })
    |> should.be_ok
  }
  |> should.equal(session.Created)
  {
    session.create_initialized(document_session, topic, fn() {
      Error(initial_summary.InvalidSummary)
    })
    |> should.be_ok
  }
  |> should.equal(session.AlreadyExists)

  session.summary(document_session, topic)
  |> should.equal(Ok(#("original-summary", 4)))
  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(4)
}

pub fn unavailable_initial_summary_is_not_acknowledged_as_created_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let document_session = session.start_with_backend(backend) |> should.be_ok
  let topic = store.topic("unavailable-initial", "document")
  session.create_initialized(document_session, topic, fn() {
    Error(initial_summary.StorageUnavailable)
  })
  |> should.equal(Error(Nil))
  store.has_document(backend, topic) |> should.equal(Ok(False))
  runtime.await(fn() { session.cached_documents(document_session) == 0 }, 100)
}

pub fn unavailable_cold_reads_do_not_return_empty_state_test() -> Nil {
  let backend = memory_store.new() |> should.be_ok
  let unavailable =
    store.Backend(
      ..backend,
      has_document: fn(_) { Error(Nil) },
      get_ops: fn(_) { Error(Nil) },
      get_summary: fn(_) { Error(store.Unavailable) },
    )
  let document_session = session.start_with_backend(unavailable) |> should.be_ok
  let topic = store.topic("unavailable-cold", "document")
  session.exists(document_session, topic) |> should.equal(Error(Nil))
  session.since(document_session, topic, 0) |> should.equal(Error(Nil))
  session.sequence_number(document_session, topic)
  |> should.equal(Error(Nil))
  session.summary(document_session, topic)
  |> should.equal(Error(store.Unavailable))
  session.published_summary(document_session, topic)
  |> should.equal(Error(git.StorageUnavailable))
  floodgate.document_response(document_session, "unavailable-cold", "document").status
  |> should.equal(503)
  session.cached_documents(document_session) |> should.equal(0)
}

pub fn session_rejects_future_reference_sequence_number_test() -> Nil {
  let document_session = {
    session.start() |> should.be_ok
  }
  {
    session.join(document_session, "document:t:reject-future", "c1")
    |> should.be_ok
  }
  {
    session.submit(
      document_session,
      "document:t:reject-future",
      "c1",
      1,
      10,
      "a",
    )
    |> should.be_ok
  }
  |> should.equal(session.Rejected(0))
}

pub fn session_leave_removes_client_test() -> Nil {
  let document_session = {
    session.start() |> should.be_ok
  }
  { session.join(document_session, "document:t:leave", "c1") |> should.be_ok }
  session.clients(document_session, "document:t:leave")
  |> should.equal(Ok(["c1"]))
  session.leave(document_session, "document:t:leave", "c1")
  session.clients(document_session, "document:t:leave") |> should.equal(Ok([]))
}

pub fn read_presence_does_not_pin_write_minimum_sequence_number_test() -> Nil {
  let topic = "document:t:read-presence"
  let document_session = {
    session.start() |> should.be_ok
  }
  let assert session.Joined(False, 1, 0, _) = {
    session.join_sequenced(document_session, topic, "writer", "{}", 1000)
    |> should.be_ok
  }
  {
    session.join_presence(document_session, topic, "reader", session.Read)
    |> should.be_ok
  }
  |> should.be_true
  let roster =
    session.roster(document_session, topic)
    |> should.be_ok
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  let assert [#("reader", reader), #("writer", writer)] = roster
  reader |> string.contains("\"mode\":\"read\"") |> should.be_true
  writer |> string.contains("\"mode\":\"write\"") |> should.be_true

  let assert session.MessageAssigned(2, 1, _) = {
    session.submit_message(document_session, topic, "writer", 1, 1, fn(_, _) {
      "first"
    })
    |> should.be_ok
  }
  let assert session.MessageAssigned(3, 2, _) = {
    session.submit_message(document_session, topic, "writer", 2, 2, fn(_, _) {
      "second"
    })
    |> should.be_ok
  }
  Nil
}

/// The write join is part of the atomic connect snapshot and is durably ordered
/// before the client can submit its first application operation.
pub fn connect_returns_an_atomic_document_snapshot_test() -> Nil {
  let topic = "document:t:connect-snapshot"
  let document_session = {
    session.start() |> should.be_ok
  }
  {
    session.create_initialized(document_session, topic, fn() {
      Ok(Some(#("summary-4", 4)))
    })
    |> should.be_ok
  }

  let assert session.Connected(
    True,
    [],
    [#(5, join_message)],
    "summary-4",
    4,
    5,
    [],
    session.Writer(5, membership_message),
  ) = {
    session.connect(
      document_session,
      topic,
      "writer",
      session.Write,
      "{\"mode\":\"write\"}",
      "{}",
      1000,
    )
    |> should.be_ok
  }
  membership_message |> should.equal(join_message)

  let assert session.MessageAssigned(6, 5, "app-op") = {
    session.submit_message(document_session, topic, "writer", 1, 5, fn(_, _) {
      "app-op"
    })
    |> should.be_ok
  }
  let assert session.Connected(
    True,
    [#("writer", "{\"mode\":\"write\"}")],
    initial_ops,
    "summary-4",
    4,
    6,
    [],
    session.Reader,
  ) = {
    session.connect(
      document_session,
      topic,
      "reader",
      session.Read,
      "{\"mode\":\"read\"}",
      "{}",
      2000,
    )
    |> should.be_ok
  }
  initial_ops |> should.equal([#(5, join_message), #(6, "app-op")])
}

pub fn sequenced_join_and_leave_are_persisted_as_protocol_ops_test() -> Nil {
  let topic = "document:t:protocol-membership"
  let document_session = {
    session.start() |> should.be_ok
  }
  let join_data = "{\"clientId\":\"c1\",\"detail\":{\"mode\":\"write\"}}"
  let assert session.Joined(False, 1, 0, join_message) = {
    session.join_sequenced(document_session, topic, "c1", join_data, 1000)
    |> should.be_ok
  }
  join_message |> string.contains("\"type\":\"join\"") |> should.be_true

  let assert session.Left(2, 0, leave_message) = {
    session.leave_sequenced(document_session, topic, "c1", 2000) |> should.be_ok
  }
  leave_message |> string.contains("\"type\":\"leave\"") |> should.be_true
  { session.since(document_session, topic, 0) |> should.be_ok }
  |> should.equal([#(1, join_message), #(2, leave_message)])
}

pub fn reconnect_starts_from_current_sequence_checkpoint_test() -> Nil {
  let topic = "document:t:reconnect-checkpoint"
  let document_session = {
    session.start() |> should.be_ok
  }
  { session.join(document_session, topic, "c1") |> should.be_ok }
  let assert session.Assigned(1, _) = {
    session.submit(document_session, topic, "c1", 1, 0, "before-disconnect")
    |> should.be_ok
  }
  session.leave(document_session, topic, "c1")
  session.clients(document_session, topic) |> should.equal(Ok([]))

  { session.join(document_session, topic, "c2") |> should.be_ok }
  let assert session.Assigned(2, 1) = {
    session.submit(document_session, topic, "c2", 1, 0, "after-reconnect")
    |> should.be_ok
  }
  Nil
}

pub fn since_returns_history_after_sequence_number_test() -> Nil {
  let document_session = {
    session.start() |> should.be_ok
  }
  { session.join(document_session, "document:t:since", "c1") |> should.be_ok }
  let assert session.Assigned(1, _) = {
    session.submit(document_session, "document:t:since", "c1", 1, 0, "a")
    |> should.be_ok
  }
  let assert session.Assigned(2, _) = {
    session.submit(document_session, "document:t:since", "c1", 2, 0, "b")
    |> should.be_ok
  }
  { session.since(document_session, "document:t:since", 1) |> should.be_ok }
  |> should.equal([#(2, "b")])
}

pub fn submit_message_persists_the_built_message_test() -> Nil {
  let topic = "document:t:atomic-message"
  let document_session = {
    session.start() |> should.be_ok
  }
  { session.join(document_session, topic, "c1") |> should.be_ok }

  let assert session.MessageAssigned(1, 0, message) = {
    session.submit_message(
      document_session,
      topic,
      "c1",
      1,
      0,
      fn(sequence_number, minimum_sequence_number) {
        "message-"
        <> int.to_string(sequence_number)
        <> "-"
        <> int.to_string(minimum_sequence_number)
      },
    )
    |> should.be_ok
  }
  message |> should.equal("message-1-0")
  { session.since(document_session, topic, 0) |> should.be_ok }
  |> should.equal([#(1, message)])
}

pub fn summary_stores_latest_handle_test() -> Nil {
  let document_session = {
    session.start() |> should.be_ok
  }
  {
    session.set_summary(document_session, "document:t:d2", "sha-abc", 5)
    |> should.be_ok
  }
  session.summary(document_session, "document:t:d2")
  |> should.equal(Ok(#("sha-abc", 5)))
}

pub fn sequenced_summary_advances_past_response_and_stores_context_test() -> Nil {
  let topic = "document:t:sequenced-summary"
  let document_session = {
    session.start() |> should.be_ok
  }
  { session.join(document_session, topic, "c1") |> should.be_ok }
  let assert session.SummaryAssigned(1, 2, _) = {
    session.submit_summary(
      document_session,
      topic,
      "c1",
      1,
      0,
      "summary",
      "ack",
      Some("summary-handle"),
    )
    |> should.be_ok
  }
  session.summary(document_session, topic)
  |> should.equal(Ok(#("summary-handle", 1)))
  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(2)
  let assert session.Assigned(3, _) = {
    session.submit(document_session, topic, "c1", 2, 2, "after-summary")
    |> should.be_ok
  }
  Nil
}

pub fn summary_nack_does_not_replace_latest_summary_test() -> Nil {
  let topic = "document:t:nacked-summary"
  let document_session = {
    session.start() |> should.be_ok
  }
  { session.join(document_session, topic, "c1") |> should.be_ok }
  {
    session.set_summary(document_session, topic, "existing-handle", 0)
    |> should.be_ok
  }
  let assert session.SummaryAssigned(1, 2, _) = {
    session.submit_summary(
      document_session,
      topic,
      "c1",
      1,
      0,
      "invalid-summary",
      "nack",
      None,
    )
    |> should.be_ok
  }
  session.summary(document_session, topic)
  |> should.equal(Ok(#("existing-handle", 0)))
}

pub fn ops_persist_across_session_restart_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let first_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  { session.join(first_session, "document:t:persist", "c1") |> should.be_ok }
  let assert session.Assigned(_, _) = {
    session.submit(first_session, "document:t:persist", "c1", 1, 0, "DURABLE")
    |> should.be_ok
  }
  // A fresh session actor over the same store still sees the op.
  let second_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  { session.since(second_session, "document:t:persist", 0) |> should.be_ok }
  |> should.equal([#(1, "DURABLE")])
}

pub fn sequence_continues_after_session_restart_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let first_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  { session.join(first_session, "document:t:resume", "c1") |> should.be_ok }
  let assert session.Assigned(1, _) = {
    session.submit(first_session, "document:t:resume", "c1", 1, 0, "x")
    |> should.be_ok
  }
  // Fresh actor over the same store resumes numbering after the last sequence number.
  let second_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  { session.join(second_session, "document:t:resume", "c2") |> should.be_ok }
  let assert session.Assigned(2, _) = {
    session.submit(second_session, "document:t:resume", "c2", 1, 0, "y")
    |> should.be_ok
  }
  {
    session.sequence_number(second_session, "document:t:resume") |> should.be_ok
  }
  |> should.equal(2)
}

pub fn git_create_fetch_roundtrip_test() -> Nil {
  let storage = {
    memory_store.new() |> should.be_ok
  }
  { store.open(storage) |> should.be_ok }
  let body = "{\"content\":\"aGk=\",\"encoding\":\"base64\"}"
  let topic = store.topic("t", "doc")
  let assert Ok(sha) = git.create(storage, topic, "blobs", body)
  sha |> should.equal("32f95c0d1244a78b2be1bab8de17906fabb2c4a8")
  git.fetch(storage, topic, sha) |> should.equal(Ok(body))
  git.fetch(storage, topic, "nope") |> should.equal(Error(store.NotFound))
  // Historian objects are tenant-scoped, so drivers can safely reuse a
  // content-addressed object hash across documents.
  git.fetch(storage, store.topic("t", "other"), sha)
  |> should.equal(Ok(body))
  git.fetch(storage, store.topic("other-tenant", "doc"), sha)
  |> should.equal(Error(store.NotFound))
}

pub fn git_ref_roundtrip_test() -> Nil {
  let storage = {
    memory_store.new() |> should.be_ok
  }
  { store.open(storage) |> should.be_ok }
  git.create_ref(storage, "t", "heads/main", "commit-sha")
  |> should.equal(Ok(True))
  git.create_ref(storage, "t", "heads/main", "replacement")
  |> should.equal(Ok(False))
  git.get_ref(storage, "t", "refs/heads/main")
  |> should.equal(Ok("commit-sha"))
  { git.list_refs(storage, "t") |> should.be_ok }
  |> should.equal([#("refs/heads/main", "commit-sha")])
}

pub fn git_commit_history_follows_first_parent_test() -> Nil {
  let storage = {
    memory_store.new() |> should.be_ok
  }
  { store.open(storage) |> should.be_ok }
  let topic = store.topic("history", "doc")
  let first_body =
    "{\"tree\":\"tree-1\",\"parents\":[],\"message\":\"first\",\"author\":{}}"
  let assert Ok(first_sha) = git.create(storage, topic, "commits", first_body)
  let second_body =
    "{\"tree\":\"tree-2\",\"parents\":[\""
    <> first_sha
    <> "\"],\"message\":\"second\",\"author\":{}}"
  let assert Ok(second_sha) = git.create(storage, topic, "commits", second_body)

  git.commit_history_response(
    storage,
    "http://localhost",
    "history",
    topic,
    second_sha,
    2,
  )
  |> should.be_ok
  |> list.length
  |> should.equal(2)
}

// ── Per-document sequencing ────────────────────────────────────────────────

/// The point of one actor per document: work on one must not block another.
///
/// `create_initialized` runs its build closure *inside* the mailbox — which is
/// why it alone has a 10 s timeout rather than 1 s — so under the old single
/// actor a slow initial-summary build stalled every other document on the node.
/// Here a 600 ms build on one document must not delay a join on another.
pub fn slow_document_does_not_block_another_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }

  process.spawn_unlinked(fn() {
    {
      session.create_initialized(document_session, "document:t:slow", fn() {
        process.sleep(600)
        Ok(Some(#("slow-summary", 1)))
      })
      |> should.be_ok
    }
  })
  // Let the slow build take its actor's mailbox before racing it.
  process.sleep(50)

  // The slow build is genuinely mid-flight: its actor is up and holding its own
  // mailbox. Without this the timing assertion below would also pass if the
  // spawn had failed and nothing slow were running at all.
  let assert Ok(_) = session.document_owner(document_session, "document:t:slow")

  let started = now_ms()
  let session.Joined(_, _, _, _) = {
    session.join_sequenced(
      document_session,
      "document:t:fast",
      "c1",
      "{}",
      1000,
    )
    |> should.be_ok
  }
  let elapsed = now_ms() - started

  // Generous enough not to be flaky, tight enough to fail outright if the two
  // documents still share a mailbox — that would put this at ~550 ms.
  { elapsed < 300 } |> should.be_true

  // And the slow build really did take its 600 ms and then commit, so the join
  // above overlapped it rather than following it.
  process.sleep(700)
  session.summary(document_session, "document:t:slow")
  |> should.equal(Ok(#("slow-summary", 1)))
}

/// A crash now costs one document's roster instead of every document's. Under
/// the old single actor, killing the sequencer discarded `client_states` for
/// everything on the node at once.
pub fn document_crash_does_not_disturb_other_documents_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  let victim = "document:t:crash-victim"
  let bystander = "document:t:crash-bystander"

  let session.Joined(_, _, _, _) = {
    session.join_sequenced(document_session, victim, "c1", "{}", 1000)
    |> should.be_ok
  }
  let session.Joined(_, _, _, _) = {
    session.join_sequenced(document_session, bystander, "c2", "{}", 1000)
    |> should.be_ok
  }
  let victim_sequence_number = {
    session.sequence_number(document_session, victim) |> should.be_ok
  }

  let assert Ok(pid) = session.document_owner(document_session, victim)
  process.kill(pid)
  process.sleep(50)

  // The bystander kept its in-memory roster — it was never touched.
  session.clients(document_session, bystander) |> should.equal(Ok(["c2"]))

  // The victim rehydrates from storage on next touch: numbering survives, the
  // roster does not. That is the documented restart contract, now scoped to one
  // document rather than all of them.
  { session.sequence_number(document_session, victim) |> should.be_ok }
  |> should.equal(victim_sequence_number)
  session.clients(document_session, victim) |> should.equal(Ok([]))
}

/// The failure mode the ETS registry introduces: a row can outlive its actor for
/// a moment, so a caller can resolve a subject that is already dead. `call_document`
/// has to turn that into a retry rather than a panic that takes the caller — a
/// channel process, in production — down with it.
pub fn call_against_a_dead_document_actor_recovers_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  let topic = "document:t:stale-row"

  let session.Joined(_, _, _, _) = {
    session.join_sequenced(document_session, topic, "c1", "{}", 1000)
    |> should.be_ok
  }
  let before = {
    session.sequence_number(document_session, topic) |> should.be_ok
  }

  // Kill it and call straight away, without giving the owner's monitor time to
  // clear the row — so the call really does resolve a dead subject.
  let assert Ok(pid) = session.document_owner(document_session, topic)
  process.kill(pid)

  let session.Joined(_, _, _, _) = {
    session.join_sequenced(document_session, topic, "c2", "{}", 2000)
    |> should.be_ok
  }
  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(before + 1)
}

/// Reading must not be able to allocate. `session.exists` is reachable from REST
/// paths that do not require the document to exist, so routing it through
/// get-or-start would let any `GET` for an unknown id spawn an actor.
pub fn reading_an_unknown_document_starts_no_actor_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }

  {
    session.exists(document_session, "document:t:never-created") |> should.be_ok
  }
  |> should.be_false
  session.clients(document_session, "document:t:never-created")
  |> should.equal(Ok([]))
  session.roster(document_session, "document:t:never-created")
  |> should.equal(Ok([]))
  {
    session.sequence_number(document_session, "document:t:never-created")
    |> should.be_ok
  }
  |> should.equal(0)
  {
    session.since(document_session, "document:t:never-created", 0)
    |> should.be_ok
  }
  |> should.equal([])
  session.summary(document_session, "document:t:never-created")
  |> should.equal(Error(store.NotFound))

  session.cached_documents(document_session) |> should.equal(0)
}

/// The registry's ETS table belongs to the owner, so it dies with it. That is
/// what the `OneForAll` pairing is for: restarting the factory with the owner
/// takes every now-unreachable document actor down, rather than leaving them
/// holding state nothing can find. The ordering is positional and easy to break
/// silently, so pin it.
pub fn owner_restart_takes_document_actors_with_it_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  let topic = "document:t:owner-restart"

  let session.Joined(_, _, _, _) = {
    session.join_sequenced(document_session, topic, "c1", "{}", 1000)
    |> should.be_ok
  }
  let before = {
    session.sequence_number(document_session, topic) |> should.be_ok
  }
  let assert Ok(document_pid) = session.document_owner(document_session, topic)

  let assert Ok(owner_pid) = session.owner(document_session)
  process.kill(owner_pid)
  let assert Ok(_) = await_restart(document_session, owner_pid, 100)

  // No orphan: the document actor went down with the table that pointed at it.
  process.is_alive(document_pid) |> should.be_false
  session.cached_documents(document_session) |> should.equal(0)

  // And the document still works, rebuilt from storage.
  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(before)
  let session.Joined(_, _, _, _) = {
    session.join_sequenced(document_session, topic, "c2", "{}", 2000)
    |> should.be_ok
  }
  Nil
}

@external(erlang, "floodgate_ffi", "now_ms")
fn now_ms() -> Int

/// Every submit handler must write before it acks.
///
/// `Submit` and `SubmitSummary` used to reply first, unlike their
/// closure-carrying siblings `SubmitMessage` and `SubmitSummaryMessages`. The
/// caller wakes on the reply, so it could read storage back before the actor's
/// write had run — and a crash in that window would have acked a sequence number
/// that was never persisted, leaving it free to be handed to a different op on
/// rehydration.
///
/// Reading the backend *directly* here is the point: going through
/// `session.since` would queue behind the actor and pass either way.
///
/// Of the two tests below, only the summary one reliably *detects* a regression
/// — verified by reverting the fix. `Submit`'s single write almost always lands
/// before the caller wakes, so it wins the race even when the order is wrong;
/// `SubmitSummary`'s three writes are late enough to lose. This one therefore
/// documents the contract rather than guarding it. Both are deterministic in the
/// correct order, so neither is flaky.
pub fn submit_is_durable_before_it_acks_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  let topic = "document:t:durable-ack"
  { session.join(document_session, topic, "c1") |> should.be_ok }
  |> should.be_false

  let assert session.Assigned(sequence_number, _) = {
    session.submit(document_session, topic, "c1", 1, 0, "DURABLE")
    |> should.be_ok
  }
  { store.get_ops(backend, topic) |> should.be_ok }
  |> list.key_find(sequence_number)
  |> should.equal(Ok("DURABLE"))
}

pub fn submit_summary_is_durable_before_it_acks_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  let topic = "document:t:durable-summary-ack"
  { session.join(document_session, topic, "c1") |> should.be_ok }
  |> should.be_false

  let assert session.SummaryAssigned(
    summary_sequence_number,
    response_sequence_number,
    _,
  ) = {
    session.submit_summary(
      document_session,
      topic,
      "c1",
      1,
      0,
      "summary-op",
      "summary-ack",
      Some("handle-1"),
    )
    |> should.be_ok
  }
  let stored = {
    store.get_ops(backend, topic) |> should.be_ok
  }
  stored
  |> list.key_find(summary_sequence_number)
  |> should.equal(Ok("summary-op"))
  stored
  |> list.key_find(response_sequence_number)
  |> should.equal(Ok("summary-ack"))
  // The summary pointer is written last of the three, so observing the ack must
  // mean it landed too.
  store.get_summary(backend, topic)
  |> should.equal(Ok(#("handle-1", summary_sequence_number)))
}

pub fn summary_publication_writes_pointer_before_reply_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let events = process.new_subject()
  let recording =
    store.Backend(
      ..backend,
      put_op: fn(topic, sequence_number, body) {
        let result = backend.put_op(topic, sequence_number, body)
        process.send(events, case sequence_number {
          1 -> "proposal"
          _ -> "response"
        })
        result
      },
      put_summary: fn(topic, sha, sequence_number) {
        let result = backend.put_summary(topic, sha, sequence_number)
        process.send(events, "pointer")
        result
      },
      put_ref: fn(tenant, ref, sha) {
        let result = backend.put_ref(tenant, ref, sha)
        process.send(events, "ref")
        result
      },
    )
  let document_session = {
    session.start_with_backend(recording) |> should.be_ok
  }
  let topic = store.topic("publish-order", "doc")
  { session.join(document_session, topic, "writer") |> should.be_ok }
  |> should.be_false
  let assert session.SummaryMessagesAssigned(1, 2, _, _, _) = {
    session.submit_summary_messages(
      document_session,
      topic,
      "writer",
      1,
      0,
      fn(sequence_number, _, _, _, current) {
        let tree = summary_fixture.tree(recording, topic, "snapshot")
        let commit =
          summary_fixture.commit(recording, topic, tree, [], "summary")
        process.send(events, "objects")
        #(
          summary_fixture.proposal(sequence_number, 0, tree, current.0),
          summary_fixture.ack(sequence_number, commit),
          Some(commit),
        )
      },
    )
    |> should.be_ok
  }
  process.send(events, "reply")
  collect_write_events(events)
  |> should.equal(["objects", "proposal", "response", "pointer", "reply"])
  let assert Ok(#(sha, 1)) = session.summary(document_session, topic)
  session.published_summary(document_session, topic)
  |> should.equal(Ok(Some(#(sha, 1))))
  git.get_ref(backend, "publish-order", "heads/doc")
  |> should.equal(Error(store.NotFound))
}

fn collect_write_events(events: process.Subject(String)) -> List(String) {
  let assert Ok(event) = process.receive(events, 1000)
  case event {
    "reply" -> ["reply"]
    _ -> [event, ..collect_write_events(events)]
  }
}

pub fn initialized_summary_is_published_before_created_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  let topic = store.topic("initial-publish", "doc:branch")
  let assert session.Created = {
    session.create_initialized(document_session, topic, fn() {
      let tree = summary_fixture.tree(backend, topic, "initial")
      let sha = summary_fixture.commit(backend, topic, tree, [], "initial")
      Ok(Some(#(sha, 10)))
    })
    |> should.be_ok
  }
  let assert Ok(#(sha, 10)) = session.summary(document_session, topic)
  session.published_summary(document_session, topic)
  |> should.equal(Ok(Some(#(sha, 10))))
  git.get_ref(backend, "initial-publish", "heads/doc:branch")
  |> should.equal(Error(store.NotFound))
}

pub fn timed_out_call_does_not_replace_a_live_publisher_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let entered = process.new_subject()
  let finished = process.new_subject()
  let delivered = process.new_subject()
  let builds = process.new_subject()
  let blocked =
    store.Backend(..backend, put_summary: fn(topic, sha, sequence_number) {
      let release = process.new_subject()
      process.send(entered, release)
      let assert Ok(Nil) =
        process.receive(release, session.call_timeout_ms + 5000)
      backend.put_summary(topic, sha, sequence_number)
    })
  let document_session = {
    session.start_with_backend(blocked) |> should.be_ok
  }
  let topic = store.topic("blocked-publication", "doc")
  { session.join(document_session, topic, "writer") |> should.be_ok }
  |> should.be_false
  let assert Ok(owner) = session.document_owner(document_session, topic)
  let _ =
    process.spawn_unlinked(fn() {
      let result =
        session.submit_summary_messages_delivered(
          document_session,
          topic,
          "writer",
          1,
          0,
          fn(sequence_number, _, _, _, current) {
            process.send(builds, Nil)
            let tree = summary_fixture.tree(backend, topic, "blocked")
            let sha =
              summary_fixture.commit(backend, topic, tree, [], "blocked")
            #(
              summary_fixture.proposal(sequence_number, 0, tree, current.0),
              summary_fixture.ack(sequence_number, sha),
              Some(sha),
            )
          },
          fn(ops) { process.send(delivered, ops) },
        )
      process.send(finished, result)
    })
  let assert Ok(release) = process.receive(entered, 1000)
  let independent = store.topic("blocked-publication", "independent")
  { session.join(document_session, independent, "other") |> should.be_ok }
  |> should.be_false
  let assert session.Assigned(1, _) = {
    session.submit(document_session, independent, "other", 1, 0, "unblocked")
    |> should.be_ok
  }
  // This call times out while the publisher is blocked, not after it died.
  let result = session.join(document_session, topic, "late")
  process.send(release, Nil)
  let assert Error(_) = result
  session.document_owner(document_session, topic) |> should.equal(Ok(owner))
  let completed = process.receive(delivered, 1000) |> should.be_ok
  list.map(completed, fn(op) { op.0 }) |> should.equal([1, 2])
  session.since(document_session, topic, 0) |> should.equal(Ok(completed))
  process.receive(builds, 0) |> should.equal(Ok(Nil))
  process.receive(builds, 0) |> should.equal(Error(Nil))
  process.receive(delivered, 0) |> should.equal(Error(Nil))
  let assert Ok(_) = process.receive(finished, 2000)
  { store.get_ops(backend, topic) |> should.be_ok }
  |> list.length
  |> should.equal(2)
}

pub fn summary_recovery_uses_complete_durable_ack_evidence_test() -> Nil {
  assert_summary_recovery({ memory_store.new() |> should.be_ok })
}

pub fn assert_summary_recovery(backend: store.Backend) -> Nil {
  list.each(["objects", "proposal", "nack"], fn(kind) {
    let topic = store.topic("unpublished-prefix", kind)
    let tree = summary_fixture.tree(backend, topic, kind)
    let sha = summary_fixture.commit(backend, topic, tree, [], kind)
    case kind {
      "objects" -> Nil
      _ -> {
        let assert Ok(Nil) =
          store.put_op(
            backend,
            topic,
            1,
            summary_fixture.proposal(1, 0, tree, ""),
          )
        Nil
      }
    }
    case kind {
      "nack" -> {
        let assert Ok(Nil) =
          store.put_op(
            backend,
            topic,
            2,
            string.replace(
              summary_fixture.ack(1, sha),
              "summaryAck",
              "summaryNack",
            ),
          )
        Nil
      }
      _ -> Nil
    }
    let document_session = {
      session.start_with_backend(backend) |> should.be_ok
    }
    let _ = {
      session.join(document_session, topic, "reader") |> should.be_ok
    }
    session.summary(document_session, topic)
    |> should.equal(Error(store.NotFound))
  })
  list.each(
    [
      "objects", "proposal", "nack", "ack", "older-pointer", "newer-pointer",
      "initial", "malformed", "client-authored", "missing-commit", "old-ack",
      "string-contents",
    ],
    fn(kind) {
      let topic = store.topic("recover-matrix", kind)
      let tree = summary_fixture.tree(backend, topic, kind)
      let root = summary_fixture.commit(backend, topic, tree, [], "root")
      let proposed =
        summary_fixture.commit(backend, topic, tree, [root], "child")
      let latest =
        summary_fixture.commit(backend, topic, tree, [proposed], "latest")
      let assert Ok(Nil) = store.put_summary(backend, topic, root, 2)
      case kind {
        "objects" | "initial" -> Nil
        _ -> {
          let proposal = summary_fixture.proposal(5, 3, tree, root)
          let proposal = case kind {
            "string-contents" -> summary_fixture.stringify_contents(proposal)
            _ -> proposal
          }
          let assert Ok(Nil) = store.put_op(backend, topic, 5, proposal)
          Nil
        }
      }
      let ack = summary_fixture.ack(5, proposed)
      case kind {
        "objects" | "proposal" | "initial" -> Nil
        _ -> {
          let response = case kind {
            "nack" -> string.replace(ack, "summaryAck", "summaryNack")
            "malformed" -> "{\"type\":\"summaryAck\"}"
            "client-authored" ->
              string.replace(
                ack,
                "\"clientId\":null",
                "\"clientId\":\"client\"",
              )
            "missing-commit" -> summary_fixture.ack(5, "missing")
            "string-contents" -> summary_fixture.stringify_contents(ack)
            _ -> ack
          }
          let assert Ok(Nil) = store.put_op(backend, topic, 6, response)
          Nil
        }
      }
      case kind {
        "newer-pointer" -> {
          let assert Ok(Nil) = store.put_summary(backend, topic, latest, 10)
          Nil
        }
        "old-ack" -> {
          let _ =
            list.index_map(list.repeat(Nil, 1004), fn(_, index) {
              let assert Ok(Nil) = store.put_op(backend, topic, index + 7, "{}")
              Nil
            })
          Nil
        }
        _ -> Nil
      }
      let expected = case kind {
        "ack" | "older-pointer" | "old-ack" | "string-contents" -> #(
          proposed,
          5,
        )
        "newer-pointer" -> #(latest, 10)
        _ -> #(root, 2)
      }
      let before = {
        store.get_ops(backend, topic) |> should.be_ok
      }
      let document_session = {
        session.start_with_backend(backend) |> should.be_ok
      }
      { session.join(document_session, topic, "reader") |> should.be_ok }
      |> should.be_true
      session.summary(document_session, topic) |> should.equal(Ok(expected))
      { store.get_ops(backend, topic) |> should.be_ok } |> should.equal(before)
      let again = {
        session.start_with_backend(backend) |> should.be_ok
      }
      { session.join(again, topic, "reader") |> should.be_ok } |> should.be_true
      session.summary(again, topic) |> should.equal(Ok(expected))
      { store.get_ops(backend, topic) |> should.be_ok } |> should.equal(before)
    },
  )
}

pub fn acknowledged_summary_without_pointer_recovers_without_writing_during_reads_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let topic = store.topic("recover-no-pointer", "doc")
  let tree = summary_fixture.tree(backend, topic, "first")
  let sha = summary_fixture.commit(backend, topic, tree, [], "first")
  let assert Ok(Nil) =
    store.put_op(backend, topic, 5, summary_fixture.proposal(5, 0, tree, ""))
  let assert Ok(Nil) =
    store.put_op(backend, topic, 6, summary_fixture.ack(5, sha))
  { document_state.rehydrate(backend, topic) |> should.be_ok }.summary
  |> should.equal(#(sha, 5))
  store.get_summary(backend, topic) |> should.equal(Error(store.NotFound))
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  { session.join(document_session, topic, "reader") |> should.be_ok }
  |> should.be_true
  session.summary(document_session, topic) |> should.equal(Ok(#(sha, 5)))
  { session.sequence_number(document_session, topic) |> should.be_ok }
  |> should.equal(6)
  { store.get_ops(backend, topic) |> should.be_ok }
  |> list.length
  |> should.equal(2)
}

pub fn recovery_rejects_a_missing_pointer_commit_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let topic = store.topic("corrupt-publication", "doc")
  let assert Ok(Nil) = store.put_summary(backend, topic, "missing", 5)
  let assert Error(git.CorruptPublication(_)) =
    document_state.recover(backend, topic)
  Nil
}

pub fn document_heads_are_derived_without_creating_documents_test() -> Nil {
  assert_document_heads({ memory_store.new() |> should.be_ok })
}

pub fn assert_document_heads(backend: store.Backend) -> Nil {
  let topic = store.topic("ref-read", "doc")
  let tree = summary_fixture.tree(backend, topic, "head")
  let head = summary_fixture.commit(backend, topic, tree, [], "head")
  let assert Ok(Nil) = store.put_summary(backend, topic, head, 5)
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  // A stored row under the head neither changes the published head nor is
  // changed by reading it.
  let assert Ok(Nil) = git.put_ref(backend, "ref-read", "heads/doc", "stray")
  session.published_summary(document_session, topic)
  |> should.equal(Ok(Some(#(head, 5))))
  git.get_ref(backend, "ref-read", "heads/doc") |> should.equal(Ok("stray"))

  // An unknown document stays cold, even with a row under its head.
  let empty = store.topic("ref-read", "empty")
  let assert Ok(Nil) = git.put_ref(backend, "ref-read", "heads/empty", head)
  let cached = session.cached_documents(document_session)
  session.published_summary(document_session, empty) |> should.equal(Ok(None))
  session.cached_documents(document_session) |> should.equal(cached)
  { session.exists(document_session, empty) |> should.be_ok } |> should.be_false

  // Clients cannot write an existing document's head, or their own.
  session.write_ref(
    document_session,
    "ref-read",
    "doc",
    "heads/doc",
    head,
    True,
  )
  |> should.equal(session.RefReserved)
  session.write_ref(
    document_session,
    "ref-read",
    "other",
    "refs/heads/doc",
    head,
    False,
  )
  |> should.equal(session.RefReserved)
  session.write_ref(
    document_session,
    "ref-read",
    "doc",
    "heads/generic",
    head,
    True,
  )
  |> should.equal(session.RefWritten)
  let generic = store.topic("ref-read", "generic")
  { session.exists(document_session, generic) |> should.be_ok }
  |> should.be_false
  {
    session.create_initialized(document_session, generic, fn() { Ok(None) })
    |> should.be_ok
  }
  |> should.equal(session.Created)
  session.published_summary(document_session, generic)
  |> should.equal(Ok(None))
  session.write_ref(
    document_session,
    "ref-read",
    "doc",
    "heads/generic",
    head,
    False,
  )
  |> should.equal(session.RefReserved)
}

/// Published heads no longer touch the refs table, so a refs outage cannot
/// make a head unreadable. Generic ref writes still report the outage.
pub fn ref_storage_failures_do_not_affect_published_heads_test() -> Nil {
  let backend = {
    memory_store.new() |> should.be_ok
  }
  let topic = store.topic("ref-failure", "doc")
  let tree = summary_fixture.tree(backend, topic, "head")
  let head = summary_fixture.commit(backend, topic, tree, [], "head")
  let assert Ok(Nil) = store.put_summary(backend, topic, head, 5)
  let failing =
    store.Backend(
      ..backend,
      put_ref: fn(_, _, _) { Error(Nil) },
      create_ref: fn(_, _, _) { Error(Nil) },
      delete_ref: fn(_, _) { Error(Nil) },
      get_ref: fn(_, _) { Error(store.Unavailable) },
      list_refs: fn(_) { Error(Nil) },
    )
  let document_session = {
    session.start_with_backend(failing) |> should.be_ok
  }
  session.published_summary(document_session, topic)
  |> should.equal(Ok(Some(#(head, 5))))
  session.write_ref(
    document_session,
    "ref-failure",
    "doc",
    "heads/other",
    head,
    True,
  )
  |> should.equal(session.RefUnavailable)
}

pub fn published_commit_ownership_test() -> Nil {
  assert_commit_ownership({ memory_store.new() |> should.be_ok })
}

pub fn publication_failures_preserve_the_durable_prefix_test() -> Nil {
  assert_publication_failure_prefixes({ memory_store.new() |> should.be_ok })
}

pub fn assert_publication_failure_prefixes(backend: store.Backend) -> Nil {
  list.each(["object", "proposal", "response", "pointer"], fn(stage) {
    let topic = store.topic("failure-prefix", stage)
    let tree = summary_fixture.tree(backend, topic, stage)
    let commits = process.new_subject()
    let failing =
      store.Backend(
        ..backend,
        put_object: fn(namespace, sha, body) {
          case stage {
            "object" -> Error(Nil)
            _ -> backend.put_object(namespace, sha, body)
          }
        },
        put_op: fn(topic, sequence_number, body) {
          case stage, sequence_number {
            "proposal", 1 | "response", 2 -> Error(Nil)
            _, _ -> backend.put_op(topic, sequence_number, body)
          }
        },
        put_summary: fn(topic, sha, sequence_number) {
          case stage {
            "pointer" -> Error(Nil)
            _ -> backend.put_summary(topic, sha, sequence_number)
          }
        },
      )
    let publishing = {
      session.start_with_backend(failing) |> should.be_ok
    }
    { session.join(publishing, topic, "writer") |> should.be_ok }
    |> should.be_false
    let assert Ok(owner) = session.document_owner(publishing, topic)
    let result =
      session.submit_summary_messages(
        publishing,
        topic,
        "writer",
        1,
        0,
        fn(sequence_number, _, _, _, current) {
          let sha = summary_fixture.commit(failing, topic, tree, [], stage)
          process.send(commits, sha)
          #(
            summary_fixture.proposal(sequence_number, 0, tree, current.0),
            summary_fixture.ack(sequence_number, sha),
            Some(sha),
          )
        },
      )
    let assert Error(_) = result
    process.is_alive(owner) |> should.be_false
    let commit = case stage {
      "object" -> ""
      _ -> {
        let assert Ok(sha) = process.receive(commits, 1000)
        sha
      }
    }
    let durable = {
      store.get_ops(backend, topic) |> should.be_ok
    }
    let count = case stage {
      "object" | "proposal" -> 0
      "response" -> 1
      _ -> 2
    }
    list.length(durable) |> should.equal(count)
    let expected = case stage {
      "pointer" -> Some(#(commit, 1))
      _ -> None
    }
    // Shelf's one-file cap closes the failed document before recovery.
    let assert Ok(Nil) =
      store.put_document(
        backend,
        store.topic("failure-prefix", "evict-" <> stage),
      )
    let recovered = {
      session.start_with_backend(backend) |> should.be_ok
    }
    session.published_summary(recovered, topic) |> should.equal(Ok(expected))
    session.published_summary(recovered, topic) |> should.equal(Ok(expected))
    { store.get_ops(backend, topic) |> should.be_ok } |> should.equal(durable)
    { session.sequence_number(recovered, topic) |> should.be_ok }
    |> should.equal(count)
    { session.join(recovered, topic, "after") |> should.be_ok }
    |> should.be_true
    let assert session.Assigned(next, _) = {
      session.submit(recovered, topic, "after", 1, count, "next")
      |> should.be_ok
    }
    next |> should.equal(count + 1)
  })
}

pub fn assert_commit_ownership(backend: store.Backend) -> Nil {
  let tenant = "commit-ownership"
  let a = store.topic(tenant, "a")
  let b = store.topic(tenant, "b")
  let tree = summary_fixture.tree(backend, a, "shared")
  let staged = summary_fixture.commit(backend, a, tree, [], "staged")
  store.get_object(backend, a, staged)
  |> should.be_ok
  |> should.equal(backend.get_object(a, staged) |> should.be_ok)
  store.get_object(backend, b, staged) |> should.equal(Error(store.NotFound))
  // Trees are tenant-shared; commits are not, and the tree read has no
  // document-scoped fallback that could reach one.
  git.fetch(backend, b, tree)
  |> should.be_ok
  |> should.equal(git.fetch(backend, a, tree) |> should.be_ok)
  git.fetch(backend, a, staged) |> should.equal(Error(store.NotFound))
  let staged_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  session.published_summary(staged_session, a) |> should.equal(Ok(None))
  { session.exists(staged_session, a) |> should.be_ok } |> should.be_false
  {
    session.create_initialized(staged_session, a, fn() { Ok(None) })
    |> should.be_ok
  }
  |> should.equal(session.Created)
  let root = summary_fixture.commit(backend, a, tree, [], "root")
  let head = summary_fixture.commit(backend, a, tree, [root], "head")
  let assert Ok(Nil) = store.put_summary(backend, a, head, 5)
  let document_session = {
    session.start_with_backend(backend) |> should.be_ok
  }
  session.published_summary(document_session, a)
  |> should.equal(Ok(Some(#(head, 5))))
  session.published_summary(document_session, b) |> should.equal(Ok(None))
  store.get_object(backend, b, head) |> should.equal(Error(store.NotFound))
  summary_fixture.commit(backend, b, tree, [], "staged")
  |> should.equal(staged)
  git.fetch_commit(backend, b, staged)
  |> should.equal(git.fetch_commit(backend, a, staged))
  git.published_history_response(
    backend,
    "http://localhost",
    tenant,
    a,
    head,
    Some(staged),
    10,
  )
  |> should.equal(Ok(None))
  let assert Ok(Some(history)) =
    git.published_history_response(
      backend,
      "http://localhost",
      tenant,
      a,
      head,
      Some(root),
      10,
    )
  list.length(history) |> should.equal(1)
  let damaged =
    store.Backend(..backend, get_object: fn(namespace, sha) {
      case namespace == a && sha == root {
        True -> Error(store.NotFound)
        False -> backend.get_object(namespace, sha)
      }
    })
  let assert Error(git.CorruptPublication(_)) =
    git.published_history_response(
      damaged,
      "http://localhost",
      tenant,
      a,
      head,
      None,
      1,
    )

  // A commit stored in the tenant namespace does not belong to any document,
  // so a pointer naming it is damaged rather than adopted.
  let tenant_scoped =
    store.Backend(..backend, put_object: fn(_, sha, body) {
      backend.put_object(tenant, sha, body)
    })
  let shared = summary_fixture.commit(tenant_scoped, a, tree, [], "shared")
  let foreign = store.topic(tenant, "tenant-pointer")
  let assert Ok(Nil) = store.put_summary(backend, foreign, shared, 0)
  let assert Error(git.CorruptPublication(_)) =
    session.published_summary(document_session, foreign)
  Nil
}
