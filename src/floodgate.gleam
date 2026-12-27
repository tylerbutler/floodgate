//// Floodgate — Fluid Framework server on Beryl's socket runtime, with
//// Socket.IO and Phoenix Channels transports.

import beryl
import beryl/channel
import beryl/error as beryl_error
import beryl/presence
import beryl/pubsub
import beryl/transport/server as transport_server
import beryl/wire
import beryl_mist
import floodgate/admin_auth
import floodgate/auth
import floodgate/document_channel
import floodgate/document_state
import floodgate/git
import floodgate/initial_summary
import floodgate/memory_store
import floodgate/oauth
import floodgate/oauth_state
import floodgate/origin
import floodgate/presence_worker
import floodgate/session
import floodgate/shelf_store
import floodgate/socketio_transport
import floodgate/static
import floodgate/store
import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/node
import gleam/erlang/process
import gleam/http
import gleam/http/cookie
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleam/time/timestamp
import gleam/uri
import mist
import signet_fluid/jwt
import signet_fluid/types
import vestibule/auth as vestibule_auth
import vestibule/error as vestibule_error
import vestibule/user_info as vestibule_user_info

/// Runtime configuration resolved once, in `serve_with_backend`, from every
/// `FLOODGATE_*`/`GITHUB_*` environment variable the REST surface needs.
/// `pub` so `admin_authorized`/`session_user`/`handle_successful_auth`/
/// `find_or_create_admin_user` — the testable decision points that take it —
/// can be exercised directly from `floodgate_test.gleam` with a fabricated
/// config, no real HTTP request or running server involved.
pub type AuthConfig {
  AuthConfig(
    storage: store.Backend,
    token_mint_secret: option.Option(String),
    token_mint_user_id: String,
    token_mint_user_name: String,
    admin_key: String,
    /// Explicit development-only bypass for a loopback-bound admin site.
    local_admin_bypass: Bool,
    /// GitHub OAuth App credentials/callback for the admin session — see
    /// `floodgate/oauth.build_config` for how (and when) these are validated.
    github: oauth.GitHubConfig,
    /// The CSRF-state actor backing `/auth/github`'s two-phase flow.
    oauth_state: process.Subject(oauth_state.Message),
    /// `FLOODGATE_ADMIN_GITHUB_USERS`, parsed — see
    /// `admin_auth.github_login_allowed` for the allow-list decision.
    admin_github_users: option.Option(List(String)),
    /// Admin session lifetime, from `FLOODGATE_ADMIN_SESSION_TTL_SECONDS`.
    admin_session_ttl_seconds: Int,
    /// Directory the `floodgate_admin` Lustre SPA's build output (and its
    /// `index.html`) is served from — `FLOODGATE_ADMIN_STATIC_DIR`.
    admin_static_directory: String,
  )
}

type TokenMintRequest {
  TokenMintRequest(document_id: String, tenant_id: option.Option(String))
}

pub type BodyReadError {
  ExcessBody
  InvalidUtf8
  MalformedBody
}

/// Deferred body read, so routes can authorize before consuming ordinary bodies.
pub type HttpBody =
  fn() -> Result(String, BodyReadError)

pub type StorageBackendError {
  UnsupportedStorageBackend(String)
}

/// Resolve the explicit standalone runtime backend name. "ets" and "shelf" both
/// select the shelf-backed persistent store (`floodgate/shelf_store`); "ets" is
/// kept as a backward-compatible alias for the FLOODGATE_STORAGE_BACKEND value.
pub fn backend_from_name(
  name: String,
) -> Result(store.Backend, StorageBackendError) {
  case name {
    "ets" | "shelf" -> Ok(shelf_store.supervised(storage_data_directory()))
    "memory" -> Ok(memory_store.supervised())
    unsupported -> Error(UnsupportedStorageBackend(unsupported))
  }
}

/// Directory for the shelf DETS files, overridable via FLOODGATE_DATA_DIR.
fn storage_data_directory() -> String {
  getenv("FLOODGATE_DATA_DIR", "priv/floodgate_data")
}

/// Default maximum inbound WebSocket frame size (16 MiB).
const default_max_frame_bytes = 16_777_216

/// Maximum inbound WebSocket frame size, overridable via
/// FLOODGATE_MAX_FRAME_BYTES.
///
/// One value feeds all three places the limit is observable — beryl's enforced
/// `max_inbound_frame_bytes`, the `maxMessageSize` advertised in IConnected, and
/// the Engine.IO handshake's `maxPayload` — so they cannot drift. They had:
/// IConnected advertised 16 MiB while beryl enforced its own 1 MiB default and
/// the handshake advertised 1 MiB, and an oversize frame was dropped by the
/// transport with no protocol-level error.
pub fn max_frame_bytes() -> Int {
  positive_env("FLOODGATE_MAX_FRAME_BYTES", default_max_frame_bytes)
}

/// Origin policy for both socket endpoints, from FLOODGATE_ALLOWED_ORIGINS.
fn origin_policy() -> origin.OriginPolicy {
  origin.from_env(getenv("FLOODGATE_ALLOWED_ORIGINS", ""))
}

/// Read a positive integer from the environment, falling back to `default` when
/// unset, unparseable, or non-positive.
fn positive_env(name: String, default: Int) -> Int {
  case int.parse(getenv(name, "")) {
    Ok(value) if value > 0 -> value
    Ok(_) | Error(_) -> default
  }
}

/// Read a limit from the environment. beryl treats 0 as "unlimited" for the
/// connection and rate limits, so an explicit 0 must be preserved rather than
/// replaced by the default.
fn limit_env(name: String, default: Int) -> Int {
  case int.parse(getenv(name, "")) {
    Ok(value) if value >= 0 -> value
    Ok(_) | Error(_) -> default
  }
}

pub fn start(
  configured_tenant: String,
  jwt_secret: String,
) -> Result(#(beryl.Sockets, session.Session), beryl_error.StartFailure) {
  start_with_backend(
    configured_tenant,
    jwt_secret,
    shelf_store.supervised(storage_data_directory()),
  )
}

/// Start a complete Floodgate socket runtime with the supplied storage backend.
pub fn start_with_backend(
  configured_tenant: String,
  jwt_secret: String,
  storage: store.Backend,
) -> Result(#(beryl.Sockets, session.Session), beryl_error.StartFailure) {
  use pubsub_handle <- result.try(
    pubsub.start(pubsub.default_config())
    |> result.map_error(pubsub_start_failure),
  )
  let max_frame_bytes = max_frame_bytes()
  let message_rate = limit_env("FLOODGATE_MESSAGE_RATE", 1000)
  let message_burst = limit_env("FLOODGATE_MESSAGE_BURST", 2000)
  // Phoenix framing is the runtime default. The Socket.IO transport overrides
  // it per connection with Floodgate's Routerlicious codec.
  // Defaults are deliberately generous: the conformance suites open several
  // concurrent sockets from one address and burst ops during sync tests, so
  // these bound abuse without shaping normal collaboration. Set any to 0 to
  // disable that limit.
  let config =
    beryl.config(wire.phoenix_codec())
    |> beryl.with_pubsub(pubsub_handle)
    |> beryl.with_max_inbound_frame_bytes(max_frame_bytes)
    |> beryl.with_heartbeat(timeout_ms: positive_env(
      "FLOODGATE_HEARTBEAT_TIMEOUT_MS",
      60_000,
    ))
    |> beryl.with_max_connections_per_ip(limit_env(
      "FLOODGATE_MAX_CONNECTIONS_PER_IP",
      256,
    ))
    |> beryl.with_max_connections(limit_env("FLOODGATE_MAX_CONNECTIONS", 4096))
    |> beryl.with_frame_rate(per_second: message_rate, burst: message_burst)
    |> beryl.with_message_rate(per_second: message_rate, burst: message_burst)
    |> beryl.with_join_rate(
      per_second: limit_env("FLOODGATE_JOIN_RATE", 100),
      burst: limit_env("FLOODGATE_JOIN_BURST", 200),
    )
  use Nil <- result.try(
    beryl.validate_config(config)
    |> result.map_error(fn(error) {
      beryl_error.from_actor_start_error(
        actor.InitFailed(string.inspect(error)),
      )
    }),
  )
  // Server-backed presence (`presence_v1`).
  let presence_name = presence_worker.new_name()
  use presence_config <- result.try(
    presence.default_config(presence_replica())
    |> presence_replication,
  )
  let registration = document_channel.new_registration()
  let #(presence_handle, presence_spec) =
    presence_config
    |> presence.with_on_diff(fn(diff) {
      document_channel.broadcast_presence_diff(registration, diff)
    })
    |> presence.child_spec
  // Sequence state lives in one actor per document, under the registry owner
  // and factory this child spec pairs. Supervising them matters because an
  // unsupervised registry owner left every `process.call` from every channel
  // timing out with nothing to restart it, i.e. permanent service death. The
  // owner's name is allocated before the tree starts so the channel below can be
  // registered with a handle that stays valid across restarts — and it doubles
  // as the name of the registry's ETS table.
  let session_name = session.new_name()
  let document_session = session.from_name(session_name, storage)
  use #(sockets, beryl_spec) <- result.try(
    channel.child_spec(config, handlers: [
      document_channel.new(
        document_session,
        registration,
        presence_worker.from_name(presence_name),
        max_frame_bytes,
      ),
    ])
    |> result.map_error(fn(error) {
      beryl_error.from_actor_start_error(
        actor.InitFailed(string.inspect(error)),
      )
    }),
  )
  let live_tree =
    static_supervisor.new(static_supervisor.OneForAll)
    |> static_supervisor.add(presence_spec)
    |> static_supervisor.add(
      presence_worker.child_spec(
        presence_name,
        presence_handle,
        fn(socket_id, topic, event, payload) {
          document_channel.push_event(
            registration,
            socket_id,
            topic,
            event,
            payload,
          )
        },
      ),
    )
    |> static_supervisor.add(session.child_spec(session_name, storage))
    |> static_supervisor.add(beryl_spec)
    |> static_supervisor.supervised
  static_supervisor.new(static_supervisor.RestForOne)
  // The backend's own processes come first: the session actor's `store.open`
  // and its lazy rehydration both call into storage, so storage has to be up
  // before it.
  |> store.supervise(storage)
  |> static_supervisor.add(
    supervision.worker(fn() {
      use Nil <- result.try(
        store.ensure_startup_tenant(storage, configured_tenant, jwt_secret)
        |> result.map_error(fn(_) {
          actor.InitFailed("Startup tenant storage is unavailable")
        }),
      )
      actor.new(Nil)
      |> actor.on_message(fn(state, _message: Nil) { actor.continue(state) })
      |> actor.start
    }),
  )
  |> static_supervisor.add(document_channel.registration_child_spec(
    registration,
    sockets,
  ))
  |> static_supervisor.add(live_tree)
  |> store.start_supervisor()
  |> result.map(fn(_) { #(sockets, document_session) })
  |> result.map_error(beryl_error.from_actor_start_error)
}

/// The replica id beryl's presence CRDT gossips under.
///
/// The node name, not a random per-boot id: beryl re-incarnates a *known*
/// replica on restart and prunes its previous incarnation's entries, whereas a
/// fresh id every boot would leave the old replica's sessions in every peer's
/// CRDT with no tombstone ever arriving to clear them.
fn presence_replica() -> String {
  node.self() |> node.name |> atom.to_string
}

fn pubsub_start_failure(error: pubsub.PubSubError) -> beryl_error.StartFailure {
  actor.InitFailed(pubsub.describe_error(error))
  |> beryl_error.from_actor_start_error
}

/// Replicate presence across the cluster — but only when there *is* a cluster.
///
/// Gossip is peer-to-peer over a pg scope, so on an undistributed VM the only
/// peers it can ever reach are other Floodgate runtimes inside the same OS
/// process. Those are not cluster peers: they share this node's name, so they
/// share its replica id, and beryl's CRDT would merge their independent
/// documents into one another's state under a single identity. That is never
/// what a single-node deployment wants, and it is exactly what made two runtimes
/// in one test VM clobber each other's rosters.
///
/// Nothing is lost by leaving it off: `on_diff` fires for local track and
/// untrack whether or not PubSub is configured, so single-node presence is fully
/// live. A distributed node has a real name, distinct from its peers', and turns
/// replication on by having one.
fn presence_replication(
  config: presence.Config,
) -> Result(presence.Config, beryl_error.StartFailure) {
  case presence_replica() {
    "nonode@nohost" -> Ok(config)
    _ -> {
      use pubsub_handle <- result.try(
        pubsub.start(pubsub.config_with_scope("floodgate_presence"))
        |> result.map_error(pubsub_start_failure),
      )
      Ok(presence.with_pubsub(config, pubsub_handle))
    }
  }
}

@external(erlang, "floodgate_ffi", "getenv")
fn getenv(name: String, default: String) -> String

/// Upgrade path for the Phoenix Channels endpoint. The phoenix js client used
/// by `levee-driver` is pointed at `<host>/socket` and appends `/websocket`.
const phoenix_socket_path = "/socket/websocket"

/// Phoenix endpoint transport config. beryl defaults to a same-origin policy,
/// which rejects browser clients served from another origin; FLOODGATE_ALLOWED_ORIGINS
/// takes a comma-separated allow-list, or `*` to disable origin checking.
fn phoenix_transport_config() -> transport_server.TransportConfig(
  mist.Connection,
) {
  let config = transport_server.default_config(phoenix_socket_path)
  // The transport default is already SameOrigin, so that case needs no call.
  case origin_policy() {
    origin.SameOrigin -> config
    origin.AllowAll -> transport_server.with_allow_all_origins(config)
    origin.AllowList(origins) ->
      transport_server.with_allowed_origins(config, origins)
  }
}

pub fn serve(port: Int) -> Result(Nil, Nil) {
  serve_with_backend(port, shelf_store.supervised(storage_data_directory()))
}

/// Serve the complete REST and socket surface with the supplied backend.
pub fn serve_with_backend(
  port: Int,
  storage: store.Backend,
) -> Result(Nil, Nil) {
  let configured_tenant = getenv("FLOODGATE_TENANT_ID", "fluid")
  let jwt_secret = getenv("FLOODGATE_JWT_SECRET", "")
  case jwt_secret {
    "" -> Error(Nil)
    _ -> {
      let token_mint_secret = case getenv("FLOODGATE_TOKEN_MINT_SECRET", "") {
        "" -> None
        secret -> Some(secret)
      }
      let public_url =
        getenv(
          "FLOODGATE_PUBLIC_URL",
          "http://localhost:" <> int.to_string(port),
        )
      // The oauth-state actor is deliberately outside `start_with_backend`'s
      // supervision tree (see `floodgate/oauth_state`'s module doc): it is
      // ephemeral, request-scoped CSRF bookkeeping, not storage, and keeping
      // it separate means adding it never changes `start_with_backend`'s
      // return shape, which callers (including every existing test) already
      // destructure positionally.
      // Start in a lifetime owner: routine linked-start failures cannot kill
      // this reusable caller. Its normal failed initialization also releases
      // the OAuth, registration, and runtime owners already started inside it.
      let startup =
        store.start_owned(fn() {
          let oauth_state_name = oauth_state.new_name()
          use _ <- result.try(
            static_supervisor.new(static_supervisor.OneForOne)
            |> static_supervisor.add(oauth_state.child_spec(oauth_state_name))
            |> store.start_supervisor,
          )
          let config =
            AuthConfig(
              storage,
              token_mint_secret,
              getenv("FLOODGATE_TOKEN_MINT_USER_ID", "floodgate-token-mint"),
              getenv("FLOODGATE_TOKEN_MINT_USER_NAME", "Floodgate Token Mint"),
              getenv("FLOODGATE_ADMIN_KEY", ""),
              getenv("FLOODGATE_ADMIN_LOCAL_BYPASS", "") == "true",
              oauth.GitHubConfig(
                client_id: getenv("FLOODGATE_GITHUB_CLIENT_ID", ""),
                client_secret: getenv("FLOODGATE_GITHUB_CLIENT_SECRET", ""),
                // Falls back to the already-configured public URL rather than
                // requiring a third, usually-identical variable — see
                // FLOODGATE_GITHUB_REDIRECT_URI in the README if a deployment
                // fronts Floodgate at a different host for the OAuth callback.
                redirect_uri: case getenv("FLOODGATE_GITHUB_REDIRECT_URI", "") {
                  "" -> public_url <> "/auth/github/callback"
                  explicit -> explicit
                },
              ),
              process.named_subject(oauth_state_name),
              admin_auth.parse_allowlist(getenv(
                "FLOODGATE_ADMIN_GITHUB_USERS",
                "",
              )),
              positive_env(
                "FLOODGATE_ADMIN_SESSION_TTL_SECONDS",
                admin_auth.default_session_ttl_seconds,
              ),
              getenv("FLOODGATE_ADMIN_STATIC_DIR", "priv/static/admin"),
            )
          use #(channels, document_session) <- result.try(
            start_with_backend(configured_tenant, jwt_secret, storage)
            |> result.map_error(fn(error) {
              actor.InitFailed(string.inspect(error))
            }),
          )
          socketio_transport.handler(channels, origin_policy(), fn(req) {
            beryl_mist.upgrade(req, channels, phoenix_transport_config(), fn() {
              rest(
                document_session,
                config,
                public_url,
                request.map(req, fn(_) { fn() { read_raw_body(req) } }),
              )
            })
          })
          |> mist.new
          |> mist.port(port)
          // Mist binds to localhost by default, which is unreachable from
          // outside a container. FLOODGATE_BIND overrides it; the Docker
          // image sets 0.0.0.0.
          |> mist.bind(getenv("FLOODGATE_BIND", "localhost"))
          |> mist.start
        })
      case startup {
        Error(_) -> Error(Nil)
        Ok(_) -> {
          process.sleep_forever()
          Ok(Nil)
        }
      }
    }
  }
}

// REST: document lifecycle + deltas catch-up + git object storage.
/// Handle HTTP routes with a deferred, bounded UTF-8 body reader.
pub fn rest(
  document_session: session.Session,
  config: AuthConfig,
  public_url: String,
  req: request.Request(HttpBody),
) -> response.Response(mist.ResponseData) {
  use req <- body_response(normalize_restless_request(req))
  let storage = session.storage(document_session)
  case req.method, request.path_segments(req) {
    // Unauthenticated readiness probe, byte-identical to levee's
    // `HealthController`, so container healthchecks and levee's integration
    // harness (`isServerRunning`) work unchanged against either server.
    // HEAD as well as GET: Phoenix answers HEAD for every GET route, and
    // container probes (`wget --spider`, most orchestrators) use HEAD.
    method, ["health"] if method == http.Get || method == http.Head ->
      health_body() |> json_response(200)
    // Static admin UI: the `floodgate_admin` Lustre SPA, served
    // from FLOODGATE_ADMIN_STATIC_DIR — see `floodgate/static` for the
    // file-serving + SPA-fallback contract.
    method, ["admin", ..path_parts]
      if method == http.Get || method == http.Head
    -> static.serve(config.admin_static_directory, path_parts)
    // GitHub OAuth for the admin session — see `floodgate/oauth`.
    http.Get, ["auth", "github"] -> oauth_begin_response(config, req)
    http.Get, ["auth", "github", "callback"] ->
      oauth_callback_response(config, public_url, req)
    // Auth API the admin UI expects (`admin/src/floodgate_admin/api.gleam`):
    // a capability flag the login page uses to hide its dead password form
    // under Floodgate, and the session endpoints OAuth callback sessions use.
    http.Get, ["api", "auth", "config"] -> auth_config_response()
    http.Get, ["api", "auth", "me"] ->
      case session_user(req, config) {
        Error(store.NotFound) -> session_unauthorized()
        Error(store.Unavailable) -> storage_unavailable()
        Ok(user) -> me_response(user)
      }
    http.Post, ["api", "auth", "logout"] ->
      case config.local_admin_bypass {
        True -> logout_response(public_url)
        False ->
          case session_token(req) {
            Error(_) -> session_unauthorized()
            Ok(token) ->
              case store.get_admin_session(config.storage, token) {
                Error(store.NotFound) -> session_unauthorized()
                Error(store.Unavailable) -> storage_unavailable()
                Ok(_) -> {
                  use Nil <- storage_response(store.delete_admin_session(
                    config.storage,
                    token,
                  ))
                  logout_response(public_url)
                }
              }
          }
      }
    http.Post, ["api", "tenants", tenant, "token-mint"] ->
      token_mint_response(config, req, tenant)
    // Tenant management API: the minimum surface the Lustre admin UI needs
    // (`admin/src/floodgate_admin/api.gleam`), gated by an admin session or
    // FLOODGATE_ADMIN_KEY — see `authorize_admin`.
    http.Get, ["api", "tenants"] ->
      case authorize_admin(req, config) {
        Error(store.NotFound) -> admin_unauthorized()
        Error(store.Unavailable) -> storage_unavailable()
        Ok(_) -> tenants_list_response(storage)
      }
    http.Post, ["api", "tenants"] ->
      case authorize_admin(req, config) {
        Error(store.NotFound) -> admin_unauthorized()
        Error(store.Unavailable) -> storage_unavailable()
        Ok(_) -> {
          use body <- body_response(read_body(req))
          tenant_create_response(storage, body)
        }
      }
    method, ["api", "tenants", id]
      if method == http.Get || method == http.Delete
    ->
      case authorize_admin(req, config) {
        Error(store.NotFound) -> admin_unauthorized()
        Error(store.Unavailable) -> storage_unavailable()
        Ok(_) ->
          case method == http.Get {
            True -> tenant_show_response(storage, id)
            False -> tenant_delete_response(storage, id)
          }
      }
    http.Post, ["api", "tenants", id, "secrets", slot] ->
      case authorize_admin(req, config) {
        Error(store.NotFound) -> admin_unauthorized()
        Error(store.Unavailable) -> storage_unavailable()
        Ok(_) -> tenant_regenerate_secret_response(storage, id, slot)
      }
    http.Post, ["documents", tenant] -> {
      case authorize_tenant_write(req, config, tenant) {
        Error(e) ->
          auth_error_response(e) |> response.set_header("connection", "close")
        Ok(_) -> {
          use body <- body_response(read_body(req))
          // Levee: `params["id"] || generate_document_id()`.
          let document_id = case requested_document_id(body) {
            Some(id) -> id
            None -> generate_document_id()
          }
          create_document(
            document_session,
            tenant,
            document_id,
            public_url,
            body,
          )
        }
      }
    }
    http.Get, ["documents", tenant, "session", document_id] -> {
      case authorize_read(req, config, tenant, document_id) {
        Error(e) -> auth_error_response(e)
        Ok(_) ->
          case session.exists(document_session, topic(tenant, document_id)) {
            Error(Nil) -> storage_unavailable()
            Ok(False) -> not_found()
            Ok(True) ->
              json.object([
                #("ordererUrl", json.string(public_url)),
                #(
                  "historianUrl",
                  json.string(public_url <> "/repos/" <> tenant),
                ),
                #("deltaStreamUrl", json.string(public_url)),
                #("isSessionAlive", json.bool(True)),
                #("isSessionActive", json.bool(True)),
              ])
              |> json.to_string
              |> json_response(200)
          }
      }
    }
    http.Get, ["documents", tenant, document_id, "deltas"] ->
      deltas_response(document_session, config, req, tenant, document_id, False)
    http.Get, ["deltas", tenant, document_id] ->
      deltas_response(document_session, config, req, tenant, document_id, True)
    http.Get, ["documents", tenant, document_id] -> {
      case authorize_read(req, config, tenant, document_id) {
        Error(error) -> auth_error_response(error)
        Ok(_) -> document_response(document_session, tenant, document_id)
      }
    }
    method, ["documents", tenant, document_id]
      if method == http.Post || method == http.Put
    -> {
      case authorize_write(req, config, tenant, document_id) {
        Error(e) -> auth_error_response(e)
        Ok(_) -> {
          use body <- body_response(read_body(req))
          create_document(
            document_session,
            tenant,
            document_id,
            public_url,
            body,
          )
        }
      }
    }
    http.Get, ["repos", tenant, "commits"] ->
      commits_response(
        document_session,
        storage,
        config,
        public_url,
        req,
        tenant,
      )
    http.Get, ["repos", tenant, "git", "refs"] ->
      refs_response(document_session, storage, config, public_url, req, tenant)
    http.Post, ["repos", tenant, "git", "refs"] ->
      create_ref_response(document_session, config, public_url, req, tenant)
    method, ["repos", tenant, "git", "refs", ..ref_parts]
      if method == http.Get || method == http.Patch
    ->
      ref_response(
        document_session,
        storage,
        config,
        public_url,
        req,
        tenant,
        ref_parts,
        method,
      )
    method, ["repos", tenant, "git", kind]
      if method == http.Post
      && { kind == "blobs" || kind == "trees" || kind == "commits" }
    -> {
      case authorize_storage_write(req, config, tenant) {
        Error(e) -> auth_error_response(e)
        // Commits use the token's document; blobs and trees share tenant scope.
        Ok(claims) -> {
          let document_topic = topic(tenant, claims.document_id)
          use body <- body_response(read_body(req))
          case git.create(storage, document_topic, kind, body) {
            Error(git.InvalidObject) -> bad_request()
            Error(git.ObjectStorageUnavailable) -> storage_unavailable()
            // Levee's GitController returns `{sha, url}` for a created blob but
            // the *whole* object for a created tree or commit — same shape its
            // GET returns. Match that, or clients reading `tree`/`message` off
            // the create response break.
            Ok(sha) ->
              case kind {
                "blobs" ->
                  json.object([
                    #("sha", json.string(sha)),
                    #(
                      "url",
                      json.string(
                        public_url
                        <> "/repos/"
                        <> tenant
                        <> "/git/"
                        <> kind
                        <> "/"
                        <> sha,
                      ),
                    ),
                  ])
                  |> json.to_string
                  |> json_response(201)
                _ ->
                  case git.fetch_kind(storage, document_topic, kind, sha) {
                    Error(_) -> storage_unavailable()
                    Ok(data) ->
                      case
                        git.object_response(
                          storage,
                          public_url,
                          tenant,
                          document_topic,
                          kind,
                          sha,
                          data,
                          False,
                        )
                      {
                        Error(git.InvalidObject) -> bad_request()
                        Error(git.ObjectStorageUnavailable) ->
                          storage_unavailable()
                        Ok(object) ->
                          object |> json.to_string |> json_response(201)
                      }
                  }
              }
          }
        }
      }
    }
    http.Get, ["repos", tenant, "git", kind, sha]
      if kind == "blobs" || kind == "trees" || kind == "commits"
    -> {
      // Authorize *before* touching storage. The fetch used to be evaluated as
      // part of the case subject, so an unauthenticated request still did the
      // read; now the document is only opened once the caller has proved which
      // document its token is for.
      case authorize_storage_read(req, config, tenant) {
        Error(e) -> auth_error_response(e)
        Ok(claims) -> {
          let document_topic = topic(tenant, claims.document_id)
          let fetched = {
            use _ <- result.try(case kind {
              "commits" ->
                session.published_summary(document_session, document_topic)
                |> result.replace_error(503)
              _ -> Ok(option.None)
            })
            git.fetch_kind(storage, document_topic, kind, sha)
            |> result.map_error(fn(error) {
              case error {
                store.NotFound -> 404
                store.Unavailable -> 503
              }
            })
          }
          case fetched {
            Error(503) -> storage_unavailable()
            Error(_) -> not_found()
            Ok(data) -> {
              let query =
                uri.parse_query(req.query |> option.unwrap(""))
                |> result.unwrap([])
              let recursive = case list.key_find(query, "recursive") {
                Ok("1") -> True
                Ok(_) | Error(_) -> False
              }
              case
                git.object_response(
                  storage,
                  public_url,
                  tenant,
                  document_topic,
                  kind,
                  sha,
                  data,
                  recursive,
                )
              {
                Ok(object) -> object |> json.to_string |> json_response(200)
                Error(git.InvalidObject) -> bad_request()
                Error(git.ObjectStorageUnavailable) -> storage_unavailable()
              }
            }
          }
        }
      }
    }
    http.Get, _
    | http.Post, _
    | http.Put, _
    | http.Patch, _
    | http.Delete, _
    | http.Head, _
    | http.Options, _
    | http.Trace, _
    | http.Connect, _
    | http.Other(_), _
    -> response.new(404) |> response.set_body(mist.Bytes(bytes_tree.new()))
  }
}

fn token_mint_response(
  config: AuthConfig,
  req: request.Request(HttpBody),
  tenant: String,
) -> response.Response(mist.ResponseData) {
  case config.token_mint_secret {
    None -> not_found() |> response.set_header("connection", "close")
    Some(mint_secret) ->
      case
        store.get_tenant_secrets(config.storage, tenant),
        request.get_header(req, "authorization")
      {
        Error(store.Unavailable), _ -> storage_unavailable()
        Error(store.NotFound), _ -> unauthorized()
        _, Error(_) -> unauthorized()
        Ok(#(secret1, _secret2)), Ok(authorization) ->
          // The mint credential is floodgate's own, with no levee counterpart, so
          // it keeps the opaque rejection rather than levee's auth-plug wording.
          case
            auth.verify_token_mint_authorization(authorization, mint_secret)
          {
            Error(_) -> unauthorized()
            Ok(Nil) -> {
              use body <- body_response(read_body(req))
              case decode_token_mint_request(body) {
                Error(_) -> bad_request()
                Ok(mint_request) ->
                  case mint_request.tenant_id {
                    Some(body_tenant) if body_tenant != tenant -> unauthorized()
                    Some(_) | None -> {
                      let expires_in = 3600
                      let token =
                        auth.mint_token(
                          tenant,
                          mint_request.document_id,
                          [
                            "doc:read",
                            "doc:write",
                            "summary:read",
                            "summary:write",
                          ],
                          config.token_mint_user_id,
                          // Mint with the primary slot; verification tries both —
                          // see `authorize_topic_token`/the `authorize_*` REST
                          // helpers below.
                          secret1,
                          now_seconds(),
                          expires_in,
                        )
                      json.object([
                        #("jwt", json.string(token)),
                        #("expiresIn", json.int(expires_in)),
                        #(
                          "user",
                          json.object([
                            #("id", json.string(config.token_mint_user_id)),
                            #("name", json.string(config.token_mint_user_name)),
                          ]),
                        ),
                      ])
                      |> json.to_string
                      |> json_response(200)
                    }
                  }
              }
            }
          }
      }
  }
}

fn decode_token_mint_request(body: String) -> Result(TokenMintRequest, Nil) {
  let decoder = {
    use document_id <- decode.field("documentId", decode.string)
    use tenant_id <- decode.optional_field(
      "tenantId",
      None,
      decode.optional(decode.string),
    )
    decode.success(TokenMintRequest(document_id, tenant_id))
  }
  json.parse(body, decoder) |> result.replace_error(Nil)
}

/// The `Authorization` header plus the tenant lookup every `authorize_*`
/// function below shares: an unregistered tenant is reported as
/// `auth.UnknownTenant` (401, same as every other rejection — see
/// `auth_error_status`), a missing header as `auth.MissingAuthorization`.
/// Returns both active secret slots alongside the header, so callers can
/// verify against either — see `auth.verify_any` and its `_any` siblings.
fn tenant_secrets_and_header(
  req: request.Request(body),
  storage: store.Backend,
  tenant: String,
) -> Result(#(String, List(String)), auth.AuthError) {
  case
    store.get_tenant_secrets(storage, tenant),
    request.get_header(req, "authorization")
  {
    Error(store.Unavailable), _ -> Error(auth.StorageUnavailable)
    Error(store.NotFound), _ -> Error(auth.UnknownTenant(tenant))
    _, Error(_) -> Error(auth.MissingAuthorization)
    Ok(#(secret1, secret2)), Ok(authorization) ->
      Ok(#(authorization, [secret1, secret2]))
  }
}

/// Write authorization for `POST /documents/:tenant`, which has no document id
/// in its path. See `auth.verify_tenant_write_authorization`.
fn authorize_tenant_write(
  req: request.Request(body),
  config: AuthConfig,
  tenant: String,
) -> Result(types.TokenClaims, auth.AuthError) {
  use #(authorization, secrets) <- result.try(tenant_secrets_and_header(
    req,
    config.storage,
    tenant,
  ))
  auth.verify_tenant_write_authorization_any(
    authorization,
    secrets,
    tenant,
    now_seconds(),
  )
}

fn authorize_write(
  req: request.Request(body),
  config: AuthConfig,
  tenant: String,
  document_id: String,
) -> Result(types.TokenClaims, auth.AuthError) {
  use #(authorization, secrets) <- result.try(tenant_secrets_and_header(
    req,
    config.storage,
    tenant,
  ))
  auth.verify_write_authorization_any(
    authorization,
    secrets,
    tenant,
    document_id,
    now_seconds(),
  )
}

fn authorize_read(
  req: request.Request(body),
  config: AuthConfig,
  tenant: String,
  document_id: String,
) -> Result(types.TokenClaims, auth.AuthError) {
  use #(authorization, secrets) <- result.try(tenant_secrets_and_header(
    req,
    config.storage,
    tenant,
  ))
  auth.verify_read_authorization_any(
    authorization,
    secrets,
    tenant,
    document_id,
    now_seconds(),
  )
}

fn authorize_storage_read(
  req: request.Request(body),
  config: AuthConfig,
  tenant: String,
) -> Result(types.TokenClaims, auth.AuthError) {
  use #(authorization, secrets) <- result.try(tenant_secrets_and_header(
    req,
    config.storage,
    tenant,
  ))
  auth.verify_storage_read_authorization_any(
    authorization,
    secrets,
    tenant,
    now_seconds(),
  )
}

fn authorize_storage_write(
  req: request.Request(body),
  config: AuthConfig,
  tenant: String,
) -> Result(types.TokenClaims, auth.AuthError) {
  use #(authorization, secrets) <- result.try(tenant_secrets_and_header(
    req,
    config.storage,
    tenant,
  ))
  auth.verify_storage_write_authorization_any(
    authorization,
    secrets,
    tenant,
    now_seconds(),
  )
}

fn commits_response(
  document_session: session.Session,
  storage: store.Backend,
  config: AuthConfig,
  public_url: String,
  req: request.Request(body),
  tenant: String,
) -> response.Response(mist.ResponseData) {
  case authorize_storage_read(req, config, tenant) {
    Error(e) -> auth_error_response(e)
    Ok(claims) -> {
      let query =
        uri.parse_query(req.query |> option.unwrap("")) |> result.unwrap([])
      let count = case list.key_find(query, "count") {
        Error(_) -> Ok(1)
        Ok(value) ->
          case int.parse(value) {
            Ok(count) if count > 0 -> Ok(count)
            Ok(_) | Error(_) -> Error(Nil)
          }
      }
      case list.key_find(query, "sha"), count {
        Error(_), _ | Ok(""), _ | _, Error(_) -> bad_request()
        Ok(requested), Ok(count) -> {
          let document_topic = topic(tenant, claims.document_id)
          case session.published_summary(document_session, document_topic) {
            Error(_) -> storage_unavailable()
            Ok(option.None) ->
              case requested == claims.document_id {
                True -> "[]" |> json_response(200)
                False -> not_found()
              }
            Ok(option.Some(#(head, _))) -> {
              let requested = case requested == claims.document_id {
                True -> option.None
                False -> option.Some(requested)
              }
              case
                git.published_history_response(
                  storage,
                  public_url,
                  tenant,
                  document_topic,
                  head,
                  requested,
                  count,
                )
              {
                Error(_) -> storage_unavailable()
                Ok(option.None) -> not_found()
                Ok(option.Some(history)) ->
                  history
                  |> json.preprocessed_array
                  |> json.to_string
                  |> json_response(200)
              }
            }
          }
        }
      }
    }
  }
}

fn refs_response(
  document_session: session.Session,
  storage: store.Backend,
  config: AuthConfig,
  public_url: String,
  req: request.Request(body),
  tenant: String,
) -> response.Response(mist.ResponseData) {
  case authorize_storage_read(req, config, tenant) {
    Error(e) -> auth_error_response(e)
    Ok(claims) ->
      case
        session.published_summary(
          document_session,
          topic(tenant, claims.document_id),
        )
      {
        Error(_) -> storage_unavailable()
        Ok(published) -> {
          // The caller's own head is derived from its summary pointer, never
          // read from the table, so a stale generic row cannot shadow it.
          let own_head = git.summary_ref(claims.document_id)
          use refs <- storage_response(git.list_refs(storage, tenant))
          use visible <- storage_response(
            list.try_map(refs, fn(ref) {
              foreign_document_ref(storage, tenant, claims.document_id, ref.0)
              |> result.map(fn(foreign) { #(ref, foreign || ref.0 == own_head) })
            }),
          )
          let generic =
            list.filter_map(visible, fn(entry) {
              case entry.1 {
                True -> Error(Nil)
                False -> Ok(entry.0)
              }
            })
          case published {
            Some(#(sha, _)) -> [#(own_head, sha), ..generic]
            None -> generic
          }
          |> list.sort(fn(left, right) { string.compare(left.0, right.0) })
          |> list.map(fn(ref) {
            git.ref_response(public_url, tenant, ref.0, ref.1)
          })
          |> json.preprocessed_array
          |> json.to_string
          |> json_response(200)
        }
      }
  }
}

fn create_ref_response(
  document_session: session.Session,
  config: AuthConfig,
  public_url: String,
  req: request.Request(HttpBody),
  tenant: String,
) -> response.Response(mist.ResponseData) {
  case authorize_storage_write(req, config, tenant) {
    Error(e) -> auth_error_response(e)
    Ok(claims) -> {
      use body <- body_response(read_body(req))
      case git.decode_ref(body) {
        Error(_) -> bad_request()
        Ok(ref) -> {
          case
            session.write_ref(
              document_session,
              tenant,
              claims.document_id,
              ref.0,
              ref.1,
              True,
            )
          {
            session.RefUnavailable -> storage_unavailable()
            session.RefConflict -> conflict()
            session.RefReserved -> reserved_ref_response()
            session.RefWritten ->
              git.ref_response(public_url, tenant, ref.0, ref.1)
              |> json.to_string
              |> json_response(201)
          }
        }
      }
    }
  }
}

fn ref_response(
  document_session: session.Session,
  storage: store.Backend,
  config: AuthConfig,
  public_url: String,
  req: request.Request(HttpBody),
  tenant: String,
  ref_parts: List(String),
  method: http.Method,
) -> response.Response(mist.ResponseData) {
  let ref = "refs/" <> string.join(ref_parts, "/")
  case method {
    http.Get ->
      case authorize_storage_read(req, config, tenant) {
        Error(e) -> auth_error_response(e)
        Ok(claims) ->
          case foreign_document_ref(storage, tenant, claims.document_id, ref) {
            Error(Nil) -> storage_unavailable()
            Ok(True) -> not_found()
            Ok(False) -> {
              let resolved = case
                git.head_document(ref) == option.Some(claims.document_id)
              {
                True ->
                  session.published_summary(
                    document_session,
                    topic(tenant, claims.document_id),
                  )
                  |> result.map(fn(summary) {
                    option.map(summary, fn(value) { value.0 })
                  })
                False ->
                  case git.get_ref(storage, tenant, ref) {
                    Ok(sha) -> Ok(Some(sha))
                    Error(store.NotFound) -> Ok(None)
                    Error(store.Unavailable) -> Error(git.StorageUnavailable)
                  }
              }
              case resolved {
                Error(_) -> storage_unavailable()
                Ok(option.None) -> not_found()
                Ok(option.Some(sha)) ->
                  git.ref_response(public_url, tenant, ref, sha)
                  |> json.to_string
                  |> json_response(200)
              }
            }
          }
      }
    http.Patch -> {
      case authorize_storage_write(req, config, tenant) {
        Error(e) ->
          auth_error_response(e) |> response.set_header("connection", "close")
        Ok(claims) -> {
          use body <- body_response(read_body(req))
          case decode_sha(body) {
            Error(_) -> bad_request()
            Ok(sha) ->
              case
                session.write_ref(
                  document_session,
                  tenant,
                  claims.document_id,
                  ref,
                  sha,
                  False,
                )
              {
                session.RefUnavailable -> storage_unavailable()
                session.RefReserved -> reserved_ref_response()
                session.RefConflict -> conflict()
                session.RefWritten ->
                  git.ref_response(public_url, tenant, ref, sha)
                  |> json.to_string
                  |> json_response(200)
              }
          }
        }
      }
    }
    http.Post
    | http.Put
    | http.Delete
    | http.Head
    | http.Options
    | http.Trace
    | http.Connect
    | http.Other(_) -> not_found()
  }
}

fn foreign_document_ref(
  storage: store.Backend,
  tenant: String,
  caller_document: String,
  ref: String,
) -> Result(Bool, Nil) {
  case git.head_document(ref) {
    option.Some(document_id) if document_id != caller_document ->
      document_state.stored_document_exists(storage, topic(tenant, document_id))
    Some(_) | None -> Ok(False)
  }
}

fn reserved_ref_response() -> response.Response(mist.ResponseData) {
  json.object([#("error", json.string("document head is server-owned"))])
  |> json.to_string
  |> json_response(403)
}

fn decode_sha(body: String) -> Result(String, Nil) {
  json.parse(body, decode.field("sha", decode.string, decode.success))
  |> result.replace_error(Nil)
}

/// Identifies a `/deltas/{tenant}/{doc}` request as speaking the
/// Routerlicious dialect (bare-array response), as opposed to Levee's
/// `{"value": [...]}` envelope. Levee's own driver always authenticates
/// using the bearer scheme and never sends `fetchReason`; the official
/// routerlicious-driver always authenticates using the Basic scheme (a
/// base64 `user:jwt` pair), and supplies `fetchReason` only from newer
/// versions. So either marker — `fetchReason` present, or a Basic auth
/// scheme — identifies Routerlicious, covering both the historical (Basic,
/// no `fetchReason`) and modern (Basic + `fetchReason`) drivers without
/// misclassifying Levee's bearer-authenticated from/to catch-up requests.
/// Mirrors Undertow's `IsRouterliciousDeltaFetch` so both servers speak the
/// same stable dialect contract.
pub fn is_routerlicious_delta_fetch(
  authorization: option.Option(String),
  query: List(#(String, String)),
) -> Bool {
  let has_fetch_reason = list.key_find(query, "fetchReason") |> result.is_ok
  let is_basic_scheme =
    authorization
    |> option.map(fn(value) {
      value |> string.lowercase |> string.starts_with("basic ")
    })
    |> option.unwrap(False)
  has_fetch_reason || is_basic_scheme
}

fn deltas_response(
  document_session: session.Session,
  config: AuthConfig,
  req: request.Request(body),
  tenant: String,
  document_id: String,
  levee_envelope_by_default: Bool,
) -> response.Response(mist.ResponseData) {
  case authorize_read(req, config, tenant, document_id) {
    Error(e) -> auth_error_response(e)
    Ok(_) ->
      case session.exists(document_session, topic(tenant, document_id)) {
        Error(Nil) -> storage_unavailable()
        Ok(False) -> not_found()
        Ok(True) -> {
          let query =
            uri.parse_query(req.query |> option.unwrap("")) |> result.unwrap([])
          let from = case list.key_find(query, "from") {
            Ok(value) -> int.parse(value) |> result.unwrap(-1)
            Error(_) -> -1
          }
          let to = case list.key_find(query, "to") {
            Ok(value) ->
              int.parse(value) |> result.unwrap(9_223_372_036_854_775_807)
            Error(_) -> 9_223_372_036_854_775_807
          }
          use stored_ops <- storage_response(session.since(
            document_session,
            topic(tenant, document_id),
            from,
          ))
          let ops =
            stored_ops
            |> list.filter(fn(op) { op.0 <= to })
            |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
            |> list.take(2000)
          let messages =
            json.preprocessed_array(list.map(
              ops,
              session.stored_message_to_json,
            ))
          let authorization =
            request.get_header(req, "authorization") |> option.from_result
          let envelope =
            levee_envelope_by_default
            && !is_routerlicious_delta_fetch(authorization, query)
          let body = case envelope {
            True -> json.object([#("value", messages)])
            False -> messages
          }
          body |> json.to_string |> json_response(200)
        }
      }
  }
}

fn create_document(
  document_session: session.Session,
  tenant: String,
  document_id: String,
  public_url: String,
  body: String,
) -> response.Response(mist.ResponseData) {
  let document_topic = topic(tenant, document_id)
  case
    session.create_initialized(document_session, document_topic, fn() {
      initial_summary.persist(
        session.storage(document_session),
        document_topic,
        body,
        now_seconds(),
      )
    })
  {
    Error(Nil) -> storage_unavailable()
    Ok(session.AlreadyExists) -> conflict()
    Ok(session.InvalidInitialSummary) -> bad_request()
    Ok(session.Created) -> {
      create_response(document_id, tenant, public_url, enable_discovery(body))
      |> json.to_string
      |> json_response(201)
    }
  }
}

/// Levee's `DocumentController.create/2` responds with the bare document id —
/// `json(document_id)`, a JSON string — which is what `levee-driver`'s
/// `restWrapper.post<string>` consumes, and only wraps it in an object when the
/// caller asked for discovery.
pub fn create_response(
  document_id: String,
  tenant: String,
  public_url: String,
  enable_discovery: Bool,
) -> json.Json {
  case enable_discovery {
    False -> json.string(document_id)
    True ->
      json.object([
        #("id", json.string(document_id)),
        #("session", session_info_json(tenant, public_url)),
      ])
  }
}

fn session_info_json(tenant: String, public_url: String) -> json.Json {
  json.object([
    #("ordererUrl", json.string(public_url)),
    #("historianUrl", json.string(public_url <> "/repos/" <> tenant)),
    #("deltaStreamUrl", json.string(public_url)),
    #("isSessionAlive", json.bool(True)),
    #("isSessionActive", json.bool(True)),
  ])
}

/// Whether a create request asked for the discovery-shaped response.
pub fn enable_discovery(body: String) -> Bool {
  case
    json.parse(
      body,
      decode.optionally_at(["enableDiscovery"], False, decode.bool),
    )
  {
    Ok(value) -> value
    Error(_) -> False
  }
}

/// Body of `GET /health`. Kept public so the wire shape is pinned by a test
/// rather than only by a live server.
pub fn health_body() -> String {
  json.object([#("status", json.string("ok"))]) |> json.to_string
}

/// The document id a `POST /documents/:tenant` body asks for, if any. Levee's
/// `DocumentController.create/2` does `params["id"] || generate_document_id()`;
/// an absent or empty id means "generate one".
pub fn requested_document_id(body: String) -> option.Option(String) {
  case json.parse(body, decode.optionally_at(["id"], "", decode.string)) {
    Ok("") | Error(_) -> None
    Ok(id) -> Some(id)
  }
}

/// Every rejection is 401, which is the Routerlicious contract the official
/// driver is held to (`floodgate-routerlicious.test.ts`, gated for release by
/// `floodgate-readiness.json`) and a deliberate divergence from levee.
///
/// Levee's `Plugs.Auth.error_response/1` — and `signet_fluid`'s own
/// `jwt.error_to_http_code` — answer 403 for a token that authenticates but is
/// not entitled (wrong tenant/document, missing scope). Floodgate keeps 401
/// there because the two statuses are not interchangeable to a Fluid client:
/// 401 prompts a token refresh and retry, 403 is fatal. See ADR-009.
pub fn auth_error_status(error: auth.AuthError) -> Int {
  case error {
    auth.StorageUnavailable -> 503
    auth.MissingAuthorization
    | auth.BadFormat
    | auth.BadSignature
    | auth.BadClaims(_)
    | auth.UnknownTenant(_) -> 401
  }
}

/// Rejection message, matching levee's wording closely enough that clients
/// keying off the text behave identically against either server.
pub fn auth_error_message(error: auth.AuthError) -> String {
  case error {
    auth.StorageUnavailable -> "Storage is unavailable"
    auth.MissingAuthorization -> "Missing Authorization header"
    auth.BadFormat ->
      "Invalid Authorization header format. Expected: Bearer <token>"
    auth.BadSignature -> "Invalid token signature"
    auth.BadClaims(e) -> jwt.format_error(e)
    auth.UnknownTenant(tenant) -> "Unknown tenant '" <> tenant <> "'"
  }
}

fn auth_error_response(
  error: auth.AuthError,
) -> response.Response(mist.ResponseData) {
  json.object([#("error", json.string(auth_error_message(error)))])
  |> json.to_string
  |> json_response(auth_error_status(error))
}

fn unauthorized() -> response.Response(mist.ResponseData) {
  json.object([#("error", json.string("unauthorized"))])
  |> json.to_string
  |> json_response(401)
}

fn not_found() -> response.Response(mist.ResponseData) {
  json.object([#("error", json.string("not found"))])
  |> json.to_string
  |> json_response(404)
}

fn bad_request() -> response.Response(mist.ResponseData) {
  json.object([#("error", json.string("bad request"))])
  |> json.to_string
  |> json_response(400)
}

fn conflict() -> response.Response(mist.ResponseData) {
  json.object([#("error", json.string("conflict"))])
  |> json.to_string
  |> json_response(409)
}

/// A write that storage itself refused — retries exhausted, disk fault. 503 so
/// clients treat it as transient rather than as a bad request.
fn storage_unavailable() -> response.Response(mist.ResponseData) {
  json.object([#("error", json.string("storage unavailable"))])
  |> json.to_string
  |> json_response(503)
}

// ─────────────────────────────────────────────────────────────────────────────
// Tenant management API
//
// The minimum surface the Lustre admin UI's `floodgate_admin/api.gleam` needs:
// GET/POST /api/tenants, GET/DELETE /api/tenants/:id,
// POST /api/tenants/:id/secrets/:slot. Response shapes match what its
// decoders expect exactly (`tenant_decoder`, `tenant_with_secrets_decoder`,
// `tenant_list_decoder`, `regenerate_response_decoder`,
// `delete_response_decoder`) — including that `GET /api/tenants/:id` returns
// both secrets, same as levee's `TenantAdminController.show/2`, while the list
// endpoint never does.
// ─────────────────────────────────────────────────────────────────────────────

/// Bearer + constant-time comparison against FLOODGATE_ADMIN_KEY, mirroring
/// levee's `Plugs.AdminAuth`. An unset or empty admin key rejects every
/// request, so the tenant management API is opt-in rather than exposed by
/// default on existing deployments.
fn authorize_admin(
  req: request.Request(body),
  config: AuthConfig,
) -> Result(Nil, store.ReadError) {
  use authorized <- result.try(
    admin_access_authorized(
      config.local_admin_bypass,
      request.get_header(req, "authorization"),
      list.key_find(request.get_cookies(req), admin_session_cookie_name),
      config.admin_key,
      config.storage,
      now_seconds(),
    )
    |> result.replace_error(store.Unavailable),
  )
  case authorized {
    True -> Ok(Nil)
    False -> Error(store.NotFound)
  }
}

pub fn admin_access_authorized(
  local_admin_bypass: Bool,
  authorization: Result(String, Nil),
  session_cookie: Result(String, Nil),
  admin_key: String,
  storage: store.Backend,
  now: Int,
) -> Result(Bool, Nil) {
  case local_admin_bypass {
    True -> Ok(True)
    False ->
      admin_credentials_authorized(
        authorization,
        session_cookie,
        admin_key,
        storage,
        now,
      )
  }
}

/// Authorize an automation key or an admin session. Storage failures are not
/// invalid credentials, and must remain visible to the request handler.
pub fn admin_credentials_authorized(
  authorization: Result(String, Nil),
  session_cookie: Result(String, Nil),
  admin_key: String,
  storage: store.Backend,
  now: Int,
) -> Result(Bool, Nil) {
  use header_authorized <- result.try(case authorization {
    Error(_) -> Ok(False)
    Ok(value) ->
      case admin_key {
        "" -> admin_session_header_authorized(value, storage, now)
        key ->
          case auth.verify_admin_authorization(value, key) {
            Ok(_) -> Ok(True)
            Error(_) -> admin_session_header_authorized(value, storage, now)
          }
      }
  })
  case header_authorized, session_cookie {
    True, _ -> Ok(True)
    False, Ok(token) -> admin_session_token_authorized(token, storage, now)
    False, Error(_) -> Ok(False)
  }
}

fn admin_session_header_authorized(
  authorization: String,
  storage: store.Backend,
  now: Int,
) -> Result(Bool, Nil) {
  case auth.extract_token(authorization) {
    Error(_) -> Ok(False)
    Ok(token) -> admin_session_token_authorized(token, storage, now)
  }
}

fn admin_session_token_authorized(
  token: String,
  storage: store.Backend,
  now: Int,
) -> Result(Bool, Nil) {
  case store.get_admin_session(storage, token) {
    Error(store.NotFound) -> Ok(False)
    Error(store.Unavailable) -> Error(Nil)
    Ok(session) ->
      case admin_auth.session_valid(session, now) {
        False -> Ok(False)
        True ->
          case store.get_admin_user(storage, session.user_id) {
            Ok(_) -> Ok(True)
            Error(store.NotFound) -> Ok(False)
            Error(store.Unavailable) -> Error(Nil)
          }
      }
  }
}

/// Shape of every admin API error, matching levee's
/// `%{error: %{code:, message:}}`.
fn admin_error(
  code: String,
  message: String,
  status: Int,
) -> response.Response(mist.ResponseData) {
  json.object([
    #(
      "error",
      json.object([
        #("code", json.string(code)),
        #("message", json.string(message)),
      ]),
    ),
  ])
  |> json.to_string
  |> json_response(status)
}

fn admin_unauthorized() -> response.Response(mist.ResponseData) {
  admin_error("unauthorized", "Invalid admin key", 401)
}

fn admin_not_found() -> response.Response(mist.ResponseData) {
  admin_error("not_found", "Tenant not found", 404)
}

// ─────────────────────────────────────────────────────────────────────────────
// Admin auth API — the session/OAuth surface the Lustre admin UI expects
// (`admin/src/floodgate_admin/api.gleam`): GET /api/auth/config,
// GET /api/auth/me, POST /api/auth/logout, plus the GitHub OAuth entry and
// callback the login page's "Sign in with GitHub" button navigates to. See
// `floodgate/oauth`, `floodgate/oauth_state`, and `floodgate/admin_auth` for
// the OAuth exchange, CSRF-state, and user/session/allow-list logic this
// composes.
// ─────────────────────────────────────────────────────────────────────────────

/// The admin session cookie's name. Floodgate keeps this credential HttpOnly;
/// the shared SPA probes `/api/auth/me` and uses same-origin cookies when no
/// Levee bearer token exists.
const admin_session_cookie_name = "floodgate_admin_session"

/// Resolve an admin user from an authorization header or session cookie.
/// The header takes precedence. Invalid credentials return `NotFound`;
/// storage failures return `Unavailable`.
pub fn session_user(
  req: request.Request(body),
  config: AuthConfig,
) -> Result(admin_auth.AdminUser, store.ReadError) {
  case config.local_admin_bypass {
    True ->
      Ok(admin_auth.new_admin_user(
        "local",
        "local",
        "Local Admin",
        "local@localhost",
        0,
      ))
    False -> {
      use token <- result.try(
        session_token(req) |> result.replace_error(store.NotFound),
      )
      use session <- result.try(store.get_admin_session(config.storage, token))
      case admin_auth.session_valid(session, now_seconds()) {
        False -> Error(store.NotFound)
        True -> store.get_admin_user(config.storage, session.user_id)
      }
    }
  }
}

/// Extract the admin session id from a request: the authorization header
/// first, falling back to the admin session cookie.
fn session_token(req: request.Request(body)) -> Result(String, Nil) {
  case request.get_header(req, "authorization") {
    Ok(authorization) ->
      auth.extract_token(authorization) |> result.replace_error(Nil)
    Error(_) ->
      list.key_find(request.get_cookies(req), admin_session_cookie_name)
  }
}

fn session_unauthorized() -> response.Response(mist.ResponseData) {
  admin_error("unauthorized", "Invalid or expired session", 401)
}

fn me_response(
  user: admin_auth.AdminUser,
) -> response.Response(mist.ResponseData) {
  json.object([#("user", admin_user_to_json(user))])
  |> json.to_string
  |> json_response(200)
}

/// Matches the admin UI's `user_decoder` (`id`, `email`, `display_name`,
/// `created_at`) exactly, plus `github_username`/`is_admin` for callers that
/// want them — extra JSON fields are simply ignored by that decoder.
/// Floodgate has no non-admin role (see `admin_auth.AdminUser`'s document_id
/// comment), so `is_admin` is always `true`.
fn admin_user_to_json(user: admin_auth.AdminUser) -> json.Json {
  json.object([
    #("id", json.string(user.id)),
    #("email", json.string(user.email)),
    #("display_name", json.string(user.display_name)),
    #("github_username", json.string(user.github_username)),
    #("is_admin", json.bool(True)),
    #("created_at", json.int(user.created_at)),
  ])
}

fn logout_response(public_url: String) -> response.Response(mist.ResponseData) {
  json.object([#("message", json.string("logged out"))])
  |> json.to_string
  |> json_response(200)
  |> clear_admin_session_cookie(public_url)
}

/// Floodgate never implements password registration/login (no use for it —
/// GitHub OAuth is the only sign-in path), so this is a constant rather than
/// a real capability check. The admin UI's login page reads it to hide its
/// password form and "Register" link and present GitHub OAuth only, while
/// leaving Levee's own login page — which reports `true` — unchanged.
fn auth_config_response() -> response.Response(mist.ResponseData) {
  json.object([#("password_auth", json.bool(False))])
  |> json.to_string
  |> json_response(200)
}

fn oauth_begin_response(
  config: AuthConfig,
  req: request.Request(body),
) -> response.Response(mist.ResponseData) {
  let _ = req
  case oauth.begin_auth(config.github, config.oauth_state, now_seconds()) {
    Ok(url) -> redirect_response(url)
    Error(oauth.ConfigMissing(_variable)) -> {
      oauth_error_response(
        500,
        "oauth_not_configured",
        "OAuth is not configured",
      )
    }
    Error(oauth.StateStoreError(_error)) ->
      oauth_error_response(
        503,
        "oauth_unavailable",
        "Authentication is temporarily unavailable, please try again",
      )
    Error(oauth.StateInvalid) | Error(oauth.VestibuleError(_)) -> {
      oauth_error_response(500, "oauth_error", "Failed to start authentication")
    }
  }
}

fn oauth_callback_response(
  config: AuthConfig,
  public_url: String,
  req: request.Request(body),
) -> response.Response(mist.ResponseData) {
  let query =
    uri.parse_query(req.query |> option.unwrap("")) |> result.unwrap([])
  case list.key_find(query, "state") {
    Error(_) ->
      oauth_error_response(
        401,
        "state_invalid",
        "Authentication failed, please try again",
      )
    Ok(state) -> {
      let params = dict.from_list(query)
      case
        oauth.complete_auth(
          config.github,
          config.oauth_state,
          params,
          state,
          now_seconds(),
        )
      {
        Ok(auth_result) ->
          handle_successful_auth(config, public_url, auth_result)
        Error(oauth.StateInvalid) ->
          oauth_error_response(
            401,
            "state_invalid",
            "Authentication failed, please try again",
          )
        Error(oauth.ConfigMissing(_variable)) -> {
          oauth_error_response(
            500,
            "oauth_not_configured",
            "OAuth is not configured",
          )
        }
        Error(oauth.StateStoreError(_error)) ->
          oauth_error_response(
            503,
            "oauth_unavailable",
            "Authentication is temporarily unavailable, please try again",
          )
        Error(oauth.VestibuleError(error)) ->
          case vestibule_error.kind(error) {
            vestibule_error.UserInfoKind ->
              oauth_error_response(
                502,
                "provider_error",
                "Could not fetch profile from provider",
              )
            vestibule_error.ProviderKind ->
              case vestibule_error.provider_error(error) {
                Some(provider_error) -> {
                  let description =
                    vestibule_error.provider_description(provider_error)
                  let message = case description {
                    "" -> vestibule_error.provider_code(provider_error)
                    _ -> description
                  }
                  oauth_error_response(401, "oauth_failed", message)
                }
                None ->
                  oauth_error_response(
                    401,
                    "auth_failed",
                    "Authentication failed, please try again",
                  )
              }
            vestibule_error.StateMismatchKind
            | vestibule_error.InvalidNonceKind
            | vestibule_error.MissingCallbackParamKind
            | vestibule_error.CodeExchangeKind
            | vestibule_error.HttpKind
            | vestibule_error.DecodeKind
            | vestibule_error.NetworkKind
            | vestibule_error.ConfigKind
            | vestibule_error.RefreshUnsupportedKind
            | vestibule_error.CustomKind
            | vestibule_error.OtherKind ->
              oauth_error_response(
                401,
                "auth_failed",
                "Authentication failed, please try again",
              )
          }
      }
    }
  }
}

/// Find-or-create the admin user for a successful GitHub login, apply the
/// allow-list decision (`admin_auth.github_login_allowed`), and —
/// if allowed — create a session and redirect to `/admin`. Denied logins
/// redirect back to `/admin` with an error indicator rather than creating any
/// session or user record. Public (and taking the resolved `Auth` value
/// rather than doing the exchange itself) so the find-or-create/allow-list
/// composition is directly testable without a real OAuth round trip.
pub fn handle_successful_auth(
  config: AuthConfig,
  public_url: String,
  auth_result: vestibule_auth.Auth,
) -> response.Response(mist.ResponseData) {
  let github_id = vestibule_auth.uid(auth_result)
  let info = vestibule_auth.info(auth_result)
  let github_username = option.unwrap(vestibule_user_info.nickname(info), "")
  let display_name = case vestibule_user_info.name(info) {
    Some(name) -> name
    None -> github_username
  }
  let email = option.unwrap(vestibule_user_info.email(info), "")
  let now = now_seconds()
  case
    find_or_create_admin_user(
      config,
      github_id,
      github_username,
      display_name,
      email,
      now,
    )
  {
    Error(store.NotFound) ->
      redirect_response(admin_url_with_error("not_authorized"))
    Error(store.Unavailable) -> storage_unavailable()
    Ok(user) -> {
      let session =
        admin_auth.new_admin_session(
          user.id,
          now,
          config.admin_session_ttl_seconds,
        )
      use Nil <- storage_response(store.put_admin_session(
        config.storage,
        session,
      ))
      redirect_response("/admin")
      |> set_admin_session_cookie(public_url, session, config)
    }
  }
}

/// Look up (or, if allowed, create) the `AdminUser` for a GitHub identity —
/// the composition of `store.get_admin_user`/`put_admin_user` and
/// `admin_auth.github_login_allowed`/`new_admin_user` the OAuth callback
/// needs. `NotFound` means this identity cannot become an admin;
/// `Unavailable` means the storage operation failed.
pub fn find_or_create_admin_user(
  config: AuthConfig,
  github_id: String,
  github_username: String,
  display_name: String,
  email: String,
  now: Int,
) -> Result(admin_auth.AdminUser, store.ReadError) {
  case store.get_admin_user(config.storage, github_id) {
    Ok(user) -> Ok(user)
    Error(store.Unavailable) -> Error(store.Unavailable)
    Error(store.NotFound) -> {
      use count <- result.try(
        store.admin_user_count(config.storage)
        |> result.replace_error(store.Unavailable),
      )
      case
        admin_auth.github_login_allowed(
          github_username,
          config.admin_github_users,
          False,
          count > 0,
        )
      {
        False -> Error(store.NotFound)
        True -> {
          let user =
            admin_auth.new_admin_user(
              github_id,
              github_username,
              display_name,
              email,
              now,
            )
          use Nil <- result.try(
            store.put_admin_user(config.storage, user)
            |> result.replace_error(store.Unavailable),
          )
          Ok(user)
        }
      }
    }
  }
}

fn oauth_error_response(
  status: Int,
  code: String,
  message: String,
) -> response.Response(mist.ResponseData) {
  admin_error(code, message, status)
}

/// A relative, fixed `/admin`-only redirect target — deliberately never a
/// request- or cookie-supplied URL (see the module doc). Avoids the open-
/// redirect class of bug entirely, rather than needing to validate one.
fn admin_url_with_error(code: String) -> String {
  "/admin?error=" <> code
}

fn redirect_response(location: String) -> response.Response(mist.ResponseData) {
  response.new(302)
  |> response.set_header("location", location)
  |> response.set_body(mist.Bytes(bytes_tree.new()))
}

/// The response's scheme, from `public_url` — determines whether the admin
/// session cookie gets the `Secure` attribute (see `cookie.defaults`).
fn public_url_scheme(public_url: String) -> http.Scheme {
  case uri.parse(public_url) {
    Error(_) -> http.Http
    Ok(parsed) ->
      case parsed.scheme {
        Some("https") -> http.Https
        Some(_) | None -> http.Http
      }
  }
}

/// Set the admin session cookie on a response: HttpOnly, SameSite=Lax always;
/// Secure when `public_url` is HTTPS; Path=/ (it authorizes both
/// `/api/auth/*` and `/api/tenants/*`); Max-Age matching the session's
/// remaining lifetime, so the browser expires it in step with the server.
fn set_admin_session_cookie(
  resp: response.Response(mist.ResponseData),
  public_url: String,
  session: admin_auth.AdminSession,
  config: AuthConfig,
) -> response.Response(mist.ResponseData) {
  let attributes =
    cookie.Attributes(
      ..cookie.defaults(public_url_scheme(public_url)),
      max_age: Some(config.admin_session_ttl_seconds),
    )
  response.set_cookie(resp, admin_session_cookie_name, session.id, attributes)
}

fn clear_admin_session_cookie(
  resp: response.Response(mist.ResponseData),
  public_url: String,
) -> response.Response(mist.ResponseData) {
  response.expire_cookie(
    resp,
    admin_session_cookie_name,
    cookie.defaults(public_url_scheme(public_url)),
  )
}

/// `{id, name}` — the list-endpoint shape, matching `api.gleam`'s
/// `tenant_decoder`. Never carries secrets.
pub fn tenant_info_to_json(tenant: store.TenantInfo) -> json.Json {
  json.object([
    #("id", json.string(tenant.id)),
    #("name", json.string(tenant.name)),
  ])
}

/// `{id, name, secret1, secret2}` — the create/show shape, matching
/// `api.gleam`'s `tenant_with_secrets_decoder`.
pub fn tenant_with_secrets_to_json(
  tenant: store.TenantWithSecrets,
) -> json.Json {
  json.object([
    #("id", json.string(tenant.id)),
    #("name", json.string(tenant.name)),
    #("secret1", json.string(tenant.secret1)),
    #("secret2", json.string(tenant.secret2)),
  ])
}

fn tenants_list_response(
  storage: store.Backend,
) -> response.Response(mist.ResponseData) {
  use tenants <- storage_response(store.list_tenants(storage))
  json.object([
    #(
      "tenants",
      json.preprocessed_array(list.map(tenants, tenant_info_to_json)),
    ),
  ])
  |> json.to_string
  |> json_response(200)
}

/// The `{"name": "..."}` request body `POST /api/tenants` sends.
pub fn decode_tenant_name(body: String) -> Result(String, Nil) {
  json.parse(body, decode.field("name", decode.string, decode.success))
  |> result.replace_error(Nil)
}

fn tenant_create_response(
  storage: store.Backend,
  body: String,
) -> response.Response(mist.ResponseData) {
  case decode_tenant_name(body) {
    Error(_) -> admin_error("missing_fields", "Required: name", 422)
    Ok(name) -> {
      use tenant <- storage_response(store.create_tenant(storage, name))
      json.object([
        #("tenant", tenant_with_secrets_to_json(tenant)),
      ])
      |> json.to_string
      |> json_response(201)
    }
  }
}

fn tenant_show_response(
  storage: store.Backend,
  id: String,
) -> response.Response(mist.ResponseData) {
  case store.get_tenant(storage, id), store.get_tenant_secrets(storage, id) {
    Ok(info), Ok(#(secret1, secret2)) ->
      json.object([
        #(
          "tenant",
          tenant_with_secrets_to_json(store.TenantWithSecrets(
            id: info.id,
            name: info.name,
            secret1: secret1,
            secret2: secret2,
          )),
        ),
      ])
      |> json.to_string
      |> json_response(200)
    Error(store.Unavailable), _ | _, Error(store.Unavailable) ->
      storage_unavailable()
    Error(store.NotFound), _ | _, Error(store.NotFound) -> admin_not_found()
  }
}

fn tenant_delete_response(
  storage: store.Backend,
  id: String,
) -> response.Response(mist.ResponseData) {
  case store.tenant_exists(storage, id) {
    Error(Nil) -> storage_unavailable()
    Ok(False) -> admin_not_found()
    Ok(True) -> {
      // Deliberately narrow — see `store.unregister_tenant`: this does not
      // cascade to the tenant's documents, matching levee's
      // `unregister_tenant/1`.
      use Nil <- storage_response(store.unregister_tenant(storage, id))
      json.object([#("message", json.string("Tenant unregistered"))])
      |> json.to_string
      |> json_response(200)
    }
  }
}

/// Parse a `POST /api/tenants/:id/secrets/:slot` path segment. Only `"1"` and
/// `"2"` are valid — anything else, including `"01"` or `"3"`, is rejected the
/// same way levee's `Integer.parse/1` guard rejects them.
pub fn parse_tenant_slot(slot: String) -> Result(store.TenantSlot, Nil) {
  case slot {
    "1" -> Ok(store.Slot1)
    "2" -> Ok(store.Slot2)
    _ -> Error(Nil)
  }
}

fn tenant_regenerate_secret_response(
  storage: store.Backend,
  id: String,
  slot: String,
) -> response.Response(mist.ResponseData) {
  case parse_tenant_slot(slot) {
    Error(_) -> admin_error("invalid_slot", "Slot must be 1 or 2", 400)
    Ok(slot) ->
      case store.regenerate_tenant_secret(storage, id, slot) {
        Error(store.NotFound) -> admin_not_found()
        Error(store.Unavailable) -> storage_unavailable()
        Ok(secret) ->
          json.object([#("secret", json.string(secret))])
          |> json.to_string
          |> json_response(200)
      }
  }
}

fn json_response(
  body: String,
  status: Int,
) -> response.Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(mist.Bytes(bytes_tree.from_string(body)))
}

fn generate_document_id() -> String {
  crypto.strong_random_bytes(16)
  |> bit_array.base16_encode
}

fn topic(tenant: String, document_id: String) -> String {
  store.topic(tenant, document_id)
}

fn now_seconds() -> Int {
  timestamp.system_time()
  |> timestamp.to_unix_seconds_and_nanoseconds
  |> fn(value) { value.0 }
}

fn read_body(req: request.Request(HttpBody)) -> Result(String, BodyReadError) {
  req.body()
}

fn normalize_restless_request(
  req: request.Request(HttpBody),
) -> Result(request.Request(HttpBody), BodyReadError) {
  let restless =
    request.get_header(req, "content-type")
    |> result.map(fn(value) {
      let parts =
        value
        |> string.lowercase
        |> string.split(";")
        |> list.map(string.trim)
      list.contains(parts, "application/x-www-form-urlencoded")
      && list.contains(parts, "restless")
    })
    |> result.unwrap(False)
  case
    req.method == http.Post
    && restless
    && fluid_rest_path(request.path_segments(req))
  {
    False -> Ok(req)
    True -> {
      use raw <- result.try(read_body(req))
      use fields <- result.try(
        uri.parse_query(raw) |> result.replace_error(MalformedBody),
      )
      let method = case list.key_find(fields, "method") {
        Ok(value) ->
          value
          |> string.uppercase
          |> http.parse_method
          |> result.unwrap(req.method)
        Error(_) -> req.method
      }
      let req =
        fields
        |> list.fold(request.Request(..req, method: method), fn(req, field) {
          case field {
            #("header", header) ->
              case string.split_once(header, ":") {
                Ok(#(name, value)) ->
                  request.set_header(
                    req,
                    string.lowercase(name),
                    string.trim(value),
                  )
                Error(_) -> req
              }
            _ -> req
          }
        })
      // The envelope was consumed; an absent body means an empty payload,
      // never a second socket read or a client-supplied header.
      let body = list.key_find(fields, "body") |> result.unwrap("")
      Ok(request.set_body(req, fn() { Ok(body) }))
    }
  }
}

fn fluid_rest_path(path: List(String)) -> Bool {
  case path {
    ["documents", _]
    | ["documents", _, _]
    | ["documents", _, "session", _]
    | ["documents", _, _, "deltas"]
    | ["deltas", _, _]
    | ["repos", _, "commits"]
    | ["repos", _, "git", "refs", ..] -> True
    ["repos", _, "git", kind]
      | ["repos", _, "git", kind, _]
      if kind == "blobs" || kind == "trees" || kind == "commits"
    -> True
    _ -> False
  }
}

fn read_raw_body(
  req: request.Request(mist.Connection),
) -> Result(String, BodyReadError) {
  mist.read_body(req, 4_000_000)
  |> result.map(fn(req) { req.body })
  |> decode_http_body
}

/// Convert bounded HTTP bytes without turning a failed read into an empty body.
pub fn decode_http_body(
  body: Result(BitArray, mist.ReadError),
) -> Result(String, BodyReadError) {
  case body {
    Ok(bytes) -> bit_array.to_string(bytes) |> result.replace_error(InvalidUtf8)
    Error(mist.ExcessBody) -> Error(ExcessBody)
    Error(mist.MalformedBody) -> Error(MalformedBody)
  }
}

fn body_response(
  outcome: Result(value, BodyReadError),
  next: fn(value) -> response.Response(mist.ResponseData),
) -> response.Response(mist.ResponseData) {
  case outcome {
    Ok(value) -> next(value)
    Error(ExcessBody) ->
      json.object([#("error", json.string("request body too large"))])
      |> json.to_string
      |> json_response(413)
    Error(InvalidUtf8) | Error(MalformedBody) -> bad_request()
  }
}

pub const topic_prefix = store.topic_prefix

/// Default listen port when neither `PORT` nor `FLOODGATE_PORT` is set.
pub const default_port = 3000

/// Resolve the listen port, preferring `PORT` (the Docker/PaaS convention
/// levee already honours) over `FLOODGATE_PORT`, which stays available for
/// running floodgate alongside a levee server on one host.
pub fn resolve_port(port: String, floodgate_port: String) -> Int {
  case int.parse(port) {
    Ok(port) -> port
    Error(_) -> int.parse(floodgate_port) |> result.unwrap(default_port)
  }
}

pub fn main() -> Nil {
  let backend_name = getenv("FLOODGATE_STORAGE_BACKEND", "ets")
  let assert Ok(storage) = backend_from_name(backend_name)
  let port = resolve_port(getenv("PORT", ""), getenv("FLOODGATE_PORT", ""))
  let assert Ok(Nil) = serve_with_backend(port, storage)
  Nil
}

fn storage_response(
  outcome: Result(value, error),
  next: fn(value) -> response.Response(mist.ResponseData),
) -> response.Response(mist.ResponseData) {
  case outcome {
    Ok(value) -> next(value)
    Error(_) -> storage_unavailable()
  }
}

/// Read an authorized document without starting its actor. Callers must check
/// document read access before calling this function.
pub fn document_response(
  document_session: session.Session,
  tenant: String,
  document_id: String,
) -> response.Response(mist.ResponseData) {
  case session.exists(document_session, topic(tenant, document_id)) {
    Error(Nil) -> storage_unavailable()
    Ok(False) -> not_found()
    Ok(True) -> {
      use sequence_number <- storage_response(session.sequence_number(
        document_session,
        topic(tenant, document_id),
      ))
      json.object([
        #("id", json.string(document_id)),
        #("tenantId", json.string(tenant)),
        #("sequenceNumber", json.int(sequence_number)),
      ])
      |> json.to_string
      |> json_response(200)
    }
  }
}
