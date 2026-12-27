# Floodgate

A [Fluid Framework](https://fluidframework.com) server written in Gleam, running
on the BEAM.

Floodgate is **dual-mode**: one process serves both wire protocols from the same
socket runtime, session, and storage, so clients of either kind collaborate on the
same document.

| Endpoint | Clients |
|---|---|
| `/socket.io/` | Official Fluid/Routerlicious drivers (`@fluidframework/routerlicious-driver`) |
| `/socket/websocket` | Phoenix Channels clients (`@tylerbu/levee-driver`, `@tylerbu/levee-client`) |

The Phoenix endpoint is wire-compatible with the Levee Elixir server's
`DocumentChannel`, which makes Floodgate a drop-in replacement for it. See
[ADR-008](docs/adr/008-floodgate-phoenix-endpoint.md) for the dual-mode
design and [ADR-009](docs/adr/009-floodgate-standalone-repo.md) for the
verified parity surface and the known gaps.

The packages in `client/` are for development, examples, and compatibility
tests. This repository does not publish them to npm.

## Running

Floodgate refuses to start without an explicit JWT secret.

```sh
FLOODGATE_JWT_SECRET=dev-secret gleam run
```

Or as a container:

```sh
docker compose up -d --wait      # http://localhost:3000
FLOODGATE_HOST_PORT=3004 docker compose up -d --wait  # when 3000 is busy
docker compose logs -f floodgate
docker compose down -v
```

For a direct development image with passwordless local admin access:

```sh
docker build --target local -t floodgate:local-admin .
docker run --rm -p 127.0.0.1:3000:3000 \
  -e FLOODGATE_JWT_SECRET=dev-secret \
  floodgate:local-admin
```

The default Dockerfile target does not enable the bypass.

### Published container images

CI publishes the authenticated `runtime` image for `linux/amd64` to
`ghcr.io/tylerbutler/floodgate` after all required CI jobs pass.
The image includes the admin UI but does not enable the local admin bypass.

Set `FLOODGATE_JWT_SECRET` to your own secret in the host environment, then run:

```sh
docker pull ghcr.io/tylerbutler/floodgate:edge
docker run -d --name floodgate \
  -p 127.0.0.1:3000:3000 \
  -e FLOODGATE_JWT_SECRET="${FLOODGATE_JWT_SECRET:?Set your JWT secret first}" \
  -v floodgate-data:/data \
  ghcr.io/tylerbutler/floodgate:edge
```

The named volume keeps document and tenant data across container replacements.
Admin login still needs the authentication configuration below. The existing
Compose setup remains for local development and builds its own `local` image.

| Image tag | Meaning |
|---|---|
| `edge` | A successful build of the current `main` commit. Older workflow reruns do not move this tag. |
| `sha-<full commit SHA>` | A specific successful `main` build's source commit. |
| `0.1.0` | A stable server version, published from the matching `v0.1.0` Git tag. |
| `0.1` | The most recently published stable release in that minor series. |
| `latest` | The most recently published stable server release, not a development build. |

Pull requests and client release tags do not publish server images. Prerelease
and malformed server tags are rejected. Publishing an older stable version
later also moves `latest` to that release.

Tags can move, and rebuilding the same commit can produce a different image.
For an exact image, use the digest from the publishing workflow summary:

```sh
docker pull ghcr.io/tylerbutler/floodgate@sha256:<digest>
```

Replace `<digest>` with the digest value. Use the same digest reference in
`docker run` or your deployment configuration.

To publish a server release, see [RELEASING.md](RELEASING.md).

## Configuration

| Variable | Default | Purpose |
|---|---|---|
| `FLOODGATE_JWT_SECRET` | *(required)* | Verifies every REST and socket JWT for the startup tenant (see Multi-tenancy) |
| `PORT` / `FLOODGATE_PORT` | `3000` | Listen port (`PORT` wins) |
| `FLOODGATE_BIND` | `localhost` | Listen interface; containers need `0.0.0.0` |
| `FLOODGATE_TENANT_ID` | `fluid` | Id of the tenant seeded at startup from `FLOODGATE_JWT_SECRET` |
| `FLOODGATE_GITHUB_CLIENT_ID` | *(unset)* | GitHub OAuth App client id. OAuth remains disabled when unset |
| `FLOODGATE_GITHUB_CLIENT_SECRET` | *(unset)* | GitHub OAuth App client secret |
| `FLOODGATE_GITHUB_REDIRECT_URI` | `<public-url>/auth/github/callback` | Explicit OAuth callback URI |
| `FLOODGATE_ADMIN_GITHUB_USERS` | *(unset)* | Comma-separated GitHub usernames permitted to become admins. Unset denies OAuth login |
| `FLOODGATE_ADMIN_SESSION_TTL_SECONDS` | `604800` | Admin browser session lifetime |
| `FLOODGATE_ADMIN_STATIC_DIR` | `priv/static/admin` | Built Lustre admin UI directory |
| `FLOODGATE_ADMIN_LOCAL_BYPASS` | *(unset)* | Development-only browser auth bypass. Set to `true` to enable. Enable only when Floodgate is reachable exclusively through loopback. The Dockerfile's `local` target, which Compose uses, sets it. |
| `FLOODGATE_ADMIN_KEY` | *(unset)* | Bearer key for the tenant management API (see Multi-tenancy). Unset disables key access; admin sessions still work |
| `FLOODGATE_TOKEN_MINT_SECRET` | *(unset)* | Enables the token-mint endpoint |
| `FLOODGATE_TOKEN_MINT_USER_ID` | `floodgate-token-mint` | User id in minted tokens |
| `FLOODGATE_TOKEN_MINT_USER_NAME` | `Floodgate Token Mint` | User name in minted tokens |
| `FLOODGATE_STORAGE_BACKEND` | `shelf` | `shelf`/`ets` (persistent DETS) or `memory` — also selects where tenants persist |
| `FLOODGATE_DATA_DIR` | `priv/floodgate_data` | Shelf DETS directory. One file per document under `documents/t<hex tenant>/d<hex document id>.dets`, plus tenant-shared blobs/trees and shared refs, tenants, and admin data |
| `FLOODGATE_DOC_IDLE_MS` | `300000` (5 min) | Drop a document from memory once it has no connected client and has gone this long untouched — **both** its sequence state and its open DETS file. Only ever a cache drop: writes are already on disk, and everything is rebuilt from storage on the next touch. `0` disables eviction. |
| `FLOODGATE_MAX_OPEN_DOCUMENTS` | `1024` | Document files open at once. At the cap, the least recently used is closed to make room, so a burst of opens cannot exhaust file descriptors before the idle sweep runs. `0` disables the cap. |
| `FLOODGATE_PUBLIC_URL` | `http://localhost:<port>` | Externally reachable base URL |
| `FLOODGATE_ALLOWED_ORIGINS` | *(same-origin)* | Comma-separated allow-list, or `*` |

Environment names and results use UTF-8 at the Gleam boundary. The getter
preserves the native Unicode text decoded by OTP. Missing or empty values,
malformed UTF-8 name inputs, and decoded values that cannot be encoded as
Unicode select the supplied default. The internal environment setter rejects
malformed UTF-8 names or values before changing a value. Invalid OS names or
values (for example, NUL) still raise `badarg`.

**Limitation:** This is a decoded-value contract, not native-byte validation.
OTP 28 returns malformed native UTF-8 as a byte list without a fallback marker.
Floodgate preserves that list as decoded text: a raw `FF` byte becomes U+00FF
(`ÿ`), and truncated UTF-8 also becomes text instead of selecting the default.
The supported OTP environment APIs do not expose the original bytes or the
fallback status. Supply valid native Unicode configuration; do not rely on
malformed native bytes to select defaults.

Failed document initialization and head-ref probes do not retain empty session
actors, even when `FLOODGATE_DOC_IDLE_MS=0`. Failed recovery or membership reads
return an unavailable result instead of crashing the document actor. Calls to a
named actor stay bound to the PID that was monitored; a replacement cannot
receive a request intended for the previous process.

The runtime restarts dependent socket and session processes after storage,
registration, or presence failures. A memory-store restart discards its data,
re-seeds the configured tenant, and closes existing sockets; clients must
reconnect. Persistent storage retains its existing tenant secrets. The session
factory and registry restart together.

Document actors monitor their owning channels. An abnormal channel exit removes
its Fluid roster entry and sequencing membership, then announces its departure
to remaining clients. Storage failures still return errors or stop the document
actor; a timeout does not replay a write. Runtime lifetime owners wait for their
owned tree to exit before completing shutdown.

Embedded callers must handle the `Result` returned by `session.clients` and
`session.roster`. `document_channel.new_registration` allocates a named handle;
start it with `registration_child_spec` in the owning runtime tree.

### Limits

`FLOODGATE_ALLOWED_ORIGINS` applies to **both** socket endpoints. Non-browser clients —
including the official Fluid drivers — send no `Origin` and are admitted under the default
same-origin policy; the allow-list form is only needed for browser clients served from
another origin.

| Variable | Default | Purpose |
|---|---|---|
| `FLOODGATE_MAX_FRAME_BYTES` | `16777216` (16 MiB) | Inbound frame ceiling. Also what IConnected advertises as `maxMessageSize` and the Engine.IO handshake as `maxPayload` — one value, so the three cannot drift. Oversize frames close the socket. |
| `FLOODGATE_MAX_CONNECTIONS_PER_IP` | `256` | Concurrent sockets per peer address |
| `FLOODGATE_MAX_CONNECTIONS` | `4096` | Concurrent sockets node-wide |
| `FLOODGATE_MESSAGE_RATE` / `_BURST` | `1000` / `2000` | Per-socket inbound frame and decoded-message rates |
| `FLOODGATE_JOIN_RATE` / `_BURST` | `100` / `200` | Per-socket joins per second |
| `FLOODGATE_HEARTBEAT_TIMEOUT_MS` | `60000` | Server-side staleness window. A socket that sends no heartbeat within it is evicted *and* closed, so its stale reference sequence number stops pinning the document's minimum. Must be at least 2 — beryl derives its check interval as half this. |

Set a connection or rate limit to `0` to disable it. `FLOODGATE_MAX_FRAME_BYTES` and
`FLOODGATE_HEARTBEAT_TIMEOUT_MS` cannot be disabled: `0` or an invalid value selects the
default. Defaults are deliberately generous — the conformance
suites open several concurrent sockets from one address and burst ops during sync tests —
so they bound abuse without shaping normal collaboration. The per-IP limit uses the real
socket peer address and deliberately ignores `X-Forwarded-For`, which a client can set
freely; behind a proxy every connection shares the proxy's address, so enforce per-client
limits there instead.

## Multi-tenancy

Floodgate supports any number of tenants, each with its own pair of rotating JWT
secrets — dynamic tenant management, not just the one tenant/secret pair the
environment configures. Tenants ride the same storage backend selection as
documents (`FLOODGATE_STORAGE_BACKEND`): `shelf` persists them in DETS
alongside document data, `memory` keeps them in the same ephemeral store used
by tests.

### Startup tenant compatibility

`FLOODGATE_TENANT_ID` + `FLOODGATE_JWT_SECRET` still work exactly as before:
at boot, that tenant is created if it does not already exist, with
`FLOODGATE_JWT_SECRET` as its first secret slot. If the tenant already exists
(a restart against persistent shelf storage, or one already created via the
admin API below), the boot step leaves it untouched — it will not roll back a
secret the admin API has since rotated. To rotate the startup tenant's own
secret deliberately, use the admin API rather than editing the env var and
restarting.

### Two secret slots and rotation

Every tenant has two secret slots. JWT verification tries both; token minting
always uses slot 1. Regenerating one slot leaves the other valid, so a client
can be migrated to a freshly rotated secret without an outage.

### Admin UI and authentication

Floodgate serves its Gleam/Lustre admin SPA at `/admin`; it does not use
Phoenix, Elixir, or Mix. The container builds both Floodgate's Erlang shipment
and the SPA's JavaScript output with the Gleam compiler.

The development Compose stack builds the Dockerfile's `local` target and binds
port 3000 to `127.0.0.1`, so `http://localhost:3000/admin` opens as a synthetic
local administrator without OAuth. Never publish the local target on a
non-loopback interface.

Create a GitHub OAuth App with this callback:

```
https://your-floodgate.example/auth/github/callback
```

Set `FLOODGATE_GITHUB_CLIENT_ID`, `FLOODGATE_GITHUB_CLIENT_SECRET`, and
`FLOODGATE_ADMIN_GITHUB_USERS`. The allow-list is required: an unset or empty
list denies all new OAuth users, avoiding a first-login-wins bootstrap race.
Users and opaque sessions persist in the selected storage backend. Sessions
use an HttpOnly, SameSite=Lax cookie, with Secure enabled for HTTPS. OAuth
state is expiring and single-use.

The admin UI supports tenant management and GitHub OAuth. Document and Git
inspection are unavailable because the server does not implement those admin
APIs. Saved inspector links show an unsupported-state page without making
inspector requests. Email/password forms stay hidden unless `/api/auth/config`
explicitly returns `"password_auth": true`; a failed probe keeps them disabled.

An unauthenticated first visit opens sign-in without a session-expired warning.
If an active session expires, the UI asks you to sign in again and retains the
return route. Legacy `?token=` links remove the token from the current browser
history entry before the session check. Late API responses cannot replace a
newer page or session. A failed logout keeps local credentials and shows an error;
retry logout to confirm that the server session has ended.

For `FloodgateClient`, use the HTTP(S) server origin for both `httpUrl` and
`socketUrl`, such as `https://your-floodgate.example`. Socket.IO connects through
`/socket.io/`; the Phoenix Channels endpoint at `/socket` is a separate transport,
not the client's `socketUrl`. The tenant page shows this configuration and a
token-mint URL with the tenant ID percent-encoded as one path segment.

The repository-level `just build-admin` recipe builds the Floodgate-owned SPA
from `admin/` and copies it into `priv/static/admin`.

### Tenant management API

Tenant management accepts either a valid Floodgate admin session or
`FLOODGATE_ADMIN_KEY` (`Authorization: Bearer <key>`, compared in constant
time). The key remains available for automation and headless deployments.

```
GET    /api/tenants                        List tenants — {"tenants":[{"id","name"}]}, no secrets
POST   /api/tenants                        Create — body {"name"}, 201 {"tenant":{"id","name","secret1","secret2"}}
GET    /api/tenants/:id                    Show — {"tenant":{"id","name","secret1","secret2"}}
DELETE /api/tenants/:id                    Delete — {"message":"Tenant unregistered"}. Does not delete the
                                            tenant's documents; only the registration/secrets are forgotten.
POST   /api/tenants/:id/secrets/:slot      Regenerate slot 1 or 2 — {"secret":"<new value>"}
```

These shapes match the Lustre frontend in
`admin/src/floodgate_admin/api.gleam`.

## Presence

Floodgate speaks **server-backed presence (`presence_v1`)** on both socket
endpoints, on top of beryl's presence registry. Because the server binds presence
to the authenticated connection, a late joiner gets the whole roster at once and
a dropped socket stops being present immediately — neither needs a client
heartbeat or a TTL.

It is advertised in `connect_document_success`:

```json
{ "supportedFeatures": { "presence_v1": true } }
```

Clients that ignore the key are unaffected; a client that reads it opts in per
document by sending `joinPresence`.

```
joinPresence     {"meta": {...}}   → presence_state to that socket, then presence_diff to the topic
updatePresence   {"meta": {...}}   → one presence_diff carrying the old leave and new join
leavePresence    {}                → presence_diff carrying the leave
```

Server→client frames are Phoenix-shaped, so a standard Phoenix Presence client
can consume them:

```json
// presence_state
{ "user:alice": { "metas": [{ "phx_ref": "…", "client_id": "…", "panel": "sudoku" }] } }
// presence_diff
{ "joins": { … }, "leaves": {} }
// presence_error
{ "code": "invalid_meta", "message": "…" }
```

Identity is derived server-side and cannot be claimed: `key` is the token's user
id, `client_id` is the server-assigned client id, `phx_ref` is beryl's. A command
naming `key`, `session_id`, `clientId`, `phx_ref`, or `phx_ref_prev` at the top
level is rejected with `invalid_meta`; the same names inside `meta` are stripped.
Presence commands are pushes with no reply, so every rejection
(`unauthenticated`, `invalid_meta`, `not_joined`) comes back as a `presence_error`
frame.

Presence is per document connection: one registration per connection, and a
reconnect is a new client id and therefore a new session. Cross-node replication
turns itself on when the BEAM node is distributed (a named node) and stays off on
an undistributed one, where the only reachable peers would be other runtimes in
the same OS process.

## HTTP surface

```
GET    /health                             Readiness probe — {"status":"ok"}
GET    /admin/*                            Lustre admin SPA
GET    /auth/github                       Begin GitHub OAuth
GET    /auth/github/callback              Complete GitHub OAuth
GET    /api/auth/config                   Admin UI authentication capabilities
GET    /api/auth/me                       Current admin, from a session cookie or bearer token
POST   /api/auth/logout                   End the admin session
POST   /api/tenants/:tenant/token-mint     Mint a document token (development and integration)
GET    /api/tenants                        List tenants (admin session or key)
POST   /api/tenants                        Create a tenant (admin session or key)
GET    /api/tenants/:id                    Show a tenant with its secrets (admin session or key)
DELETE /api/tenants/:id                    Delete a tenant (admin session or key)
POST   /api/tenants/:id/secrets/:slot      Regenerate secret slot 1 or 2 (admin session or key)

POST   /documents/:tenant                  Create a document (id from body, or generated)
POST   /documents/:tenant/:id              Create a document with an explicit id
GET    /documents/:tenant/:id              Document metadata
GET    /documents/:tenant/session/:id      Session discovery
GET    /documents/:tenant/:id/deltas       Ops catch-up
GET    /deltas/:tenant/:id                 Ops catch-up (Levee-style path)

GET    /repos/:tenant/commits              Commit history
GET    /repos/:tenant/git/refs             List refs
POST   /repos/:tenant/git/refs             Create a ref
GET    /repos/:tenant/git/refs/*path       Read a ref
PATCH  /repos/:tenant/git/refs/*path       Update a ref
POST   /repos/:tenant/git/{blobs,trees,commits}       Create a git object
GET    /repos/:tenant/git/{blobs,trees,commits}/:sha  Read a git object
```

For ordinary document-create and git-write requests, Floodgate authorizes the
caller before it consumes the body. Session discovery, deltas, and historian
reads authorize before document storage access. Read-only requests for missing
document files do not evict active tables at the open-file cap.
Early document-create and git-ref PATCH auth rejections close the HTTP/1.1
connection so unread bodies cannot become subsequent requests.

Floodgate returns `404` and closes the connection for token minting when
`FLOODGATE_TOKEN_MINT_SECRET` is unset, without a tenant-secret lookup or body read.

HTTP request bodies are limited to 4,000,000 bytes, independently of the
WebSocket frame limit. For an authorized ordinary request, a body that exceeds
this limit returns `413`; invalid UTF-8 or a malformed body returns `400`.
These failures do not create an empty document or initial summary.

RestLess form tunneling uses `POST` with
`Content-Type: application/x-www-form-urlencoded;restless` and applies only to
the supported `/documents`, `/deltas`, and `/repos` route paths above. The
envelope can supply the method, repeated `header` fields, and a `body` field.
Floodgate must read this bounded envelope before it can verify tunneled
credentials.
Tunneled authorization does not require an additional outer credential. A header's
value is trimmed after the first colon; a space after the colon is optional.
An omitted tunneled body is empty. Floodgate does not use
`x-floodgate-restless-body` as a body source.

RestLess does not rewrite `/admin`, `/api`, `/auth`, `/health`, or unknown
paths. Those routes keep their normal methods, headers, and body readers.

### Published summary versions

A version ID is a published commit SHA. Uploading a tree or commit stages
an object; it does not publish a version. Submit `summarize` through either
Socket.IO or Phoenix with these fields:

| Field | First summary | Later summary |
|---|---|---|
| `handle` | Uploaded tree SHA | Uploaded tree SHA |
| `head` | `""` | Current published commit SHA `H` |
| `parents` | `[]` | `[H]` |

A document's initial summary already counts as a published head. A stale
proposal receives a sequenced `summaryNack`; retry against the accepted head.

Session calls allow 15 seconds for storage-backed work. A timeout does not
cancel or replay a dispatched mutation. The document actor queues durable op
delivery in sequence order, including a summary that finishes after its caller
times out. Clients can also read those ops through `requestOps` or delta
catch-up. An idle-sweep race retries once only when an admission receipt proves
that the old actor did not start the request.

The document actor writes the summary objects, proposal, response, and summary
pointer in that order. It replies with normal publication success after the
pointer write. The pointer stores the proposal sequence number, not the
acknowledgement sequence number. Floodgate does not store
`refs/heads/<document-id>`; every read derives that ref from the pointer. After
an interrupted publication, the actor finds the newest server `summaryAck` in
the op log whose commit exists, and finishes the pointer write without adding
another proposal or response. An authorized history or own-head read triggers
recovery before any socket opens. See
[ADR-011](docs/adr/011-derived-summary-heads.md).

Use `GET /repos/:tenant/commits?sha=<document-id>&count=<positive-count>` for
newest-first, first-parent history. Use a published commit SHA as `sha` to read
from an older version. The default count is one. The official storage service
supports `getVersions`, `getSnapshotTree`, and `readBlob`; loading an older
snapshot does not change the live head.

Commits belong to documents. Blobs and trees are tenant-shared so driver
upload caches can reuse them. A commit outside the document's namespace never
becomes part of its history.

Own documents without a summary return `[]`. Foreign or unpublished history
IDs return 404; malformed history parameters return 400. Damaged known
publication objects and failed recovery writes return 503. Clients cannot
POST or PATCH reserved document-head refs (403). Ref lists include the caller's
own head, omit foreign document heads, and keep unrelated generic refs. Raw
commit GET can read an own staged commit, but it cannot read another
document's distinct commit.

## Development

Install the tools from `mise.toml` with `mise install`. The client workspace and
the website also need Node.js and pnpm. Just coordinates the top-level tasks
across Gleam, the npm client, the website, and Docker. The Gleam
recipes delegate to Trellis, which reads workspace configuration from the root
`gleam.toml` and uses each package's target (Erlang for the server, JavaScript
for the admin UI).

```sh
just build
just test
just format
just run
```

For Gleam-only work, use `trellis run check`, `trellis run test`, or
`trellis run format --check`. Add `floodgate` or `floodgate_admin` to select one
package. Run `trellis doctor` to check workspace and changelog configuration.

The persistent summary case starts its own Shelf-backed server, publishes two
versions, restarts the process with the same data directory, reads both
snapshots before reconnecting, and publishes a third child. It uses a temporary
directory and a free local port, and removes only its own process and data.
Without the compatibility opt-in, it does not start a server.

```sh
FLOODGATE_ROUTERLICIOUS_COMPAT=1 pnpm --dir client exec vitest run \
  test/conformance/floodgate-summary-recovery.test.ts
```

The Fluid canonical gate installs a filtered upstream Fluid workspace, builds
`@fluid-private/test-end-to-end-tests`, and runs Fluid's unmodified real-service
suite with its custom Routerlicious endpoint configured for a local,
memory-backed Floodgate instance. CI runs it on pull requests and on pushes
to `main`.

Each of these integration recipes starts its own memory-backed server:

```sh
just test-fluid-canonical ../FluidFramework  # Fluid's end-to-end suite
just test-dual-mode    # Routerlicious and Phoenix conformance, one process
just test-example      # example app integration; also test-todo, test-presence
```

`just test-routerlicious` runs only the Routerlicious conformance suite against
a server that is already running on port 3000.

## Architecture

Floodgate composes several sibling libraries rather than implementing the
protocol itself:

| Library | Role |
|---|---|
| [`spillway`](https://github.com/tylerbutler/spillway) | Fluid protocol: message types, sequencing, validation, signals, nacks |
| [`beryl`](https://github.com/tylerbutler/beryl) | Supervised per-socket runtime, channel routing, pubsub, presence, Phoenix framing |
| [`windsock`](https://github.com/tylerbutler/windsock) | Engine.IO/Socket.IO framing primitives |
| [`signet_fluid`](https://github.com/tylerbutler/signet) | JWT signing, verification, and Fluid token scopes |
| [`silt`](https://github.com/tylerbutler/silt) | Git object model for the Historian storage surface |
| [`shelf`](https://hex.pm/packages/shelf) | DETS-backed persistent storage |
| [`mist`](https://hex.pm/packages/mist) | HTTP/WebSocket server |

## License

MIT
