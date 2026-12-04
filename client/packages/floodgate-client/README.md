# @tylerbu/floodgate-client

Client integration for the standalone Floodgate Gleam service using the
official `@fluidframework/routerlicious-driver`.

## Status

This package remains in the workspace for development, examples, and
compatibility tests. This repository has no client release or npm publishing
pipeline. Floodgate passes the required Routerlicious conformance suite against
both supported storage backends. The package remains independent and does not
depend on `@tylerbu/levee-driver`.

Levee and Floodgate are separate, supported server stacks:

- `@tylerbu/levee-client` uses the custom Phoenix Channels Levee driver.
- `@tylerbu/floodgate-client` uses the official Routerlicious driver.

Floodgate also supports `@tylerbu/levee-client` through its Phoenix endpoint.

## Installation

This repository does not publish the package to npm. Use it from this
workspace:

```json
{
  "dependencies": {
    "@tylerbu/floodgate-client": "workspace:^"
  }
}
```

## High-level API

```typescript
import { FloodgateClient } from "@tylerbu/floodgate-client";
import { SharedMap } from "@fluidframework/map";

const client = new FloodgateClient({
  connection: {
    httpUrl: "http://localhost:3000",
    tenantId: "fluid",
    tokenProvider,
    user: { id: "user-1", name: "User One" },
  },
});

const schema = { initialObjects: { map: SharedMap } };
const { container } = await client.createContainer(schema, "2");
const documentId = await container.attach();

const { container: loaded } = await client.getContainer(
  documentId,
  schema,
  "2",
);
```

## Token provider

Use `RemoteFloodgateTokenProvider` to authenticate against the Floodgate
`POST /api/tenants/:tenant/token-mint` endpoint with a bearer credential:

```typescript
import {
  FloodgateClient,
  RemoteFloodgateTokenProvider,
} from "@tylerbu/floodgate-client";

const tokenProvider = new RemoteFloodgateTokenProvider(
  "http://localhost:3000/api/tenants/fluid/token-mint",
  process.env.FLOODGATE_TOKEN_MINT_SECRET,
);

// Resolve user identity before constructing the client
const user = await tokenProvider.resolveUser("fluid");

const client = new FloodgateClient({
  connection: {
    httpUrl: "http://localhost:3000",
    tenantId: "fluid",
    tokenProvider,
    user,
  },
});
```

Tokens are cached until one minute before the server-reported expiry.
Concurrent orderer and storage calls for the same tenant and document share
one pending request. Expired entries are removed during token requests.
Pass `true` as the third argument to `fetchOrdererToken` or `fetchStorageToken`
to bypass the cache. Refresh calls share a pending request for the same tenant
and document; other calls wait for that request instead of using an old token.
After a successful fetch, `tokenProvider.resolvedUser` holds the validated
server-returned identity. A failed request clears that identity and is not
cached, so the next call can retry.

Audience members use their `IUser.id` as the display name when the peer does
not supply a string `name`. Each peer must have a nonempty string `id`.

## Driver adapter

```typescript
import {
  createFloodgateClientAdapter,
  type FloodgateTokenProvider,
} from "@tylerbu/floodgate-client";

const tokenProvider: FloodgateTokenProvider = {
  fetchOrdererToken: async () => ({ jwt: "..." }),
  fetchStorageToken: async () => ({ jwt: "..." }),
};

const floodgate = createFloodgateClientAdapter({
  httpUrl: "http://localhost:3000",
  tenantId: "fluid",
  tokenProvider,
});

const serviceFactory = floodgate.documentServiceFactory;
const resolvedUrl = floodgate.createResolvedUrl("document-id");
```

`FloodgateClient` parallels the core `LeveeClient` create/load API where that
improves portability, while the packages remain independent so each server can
expose stack-specific capabilities.

Pass logical, unencoded tenant and document IDs to the adapter and
`createRequestForDocument`. Both IDs must be nonempty. The adapter encodes
each ID as one URL path segment and keeps the logical document ID in
`resolvedUrl.id`. When the resolver reads a URL, it ignores query strings
and fragments and decodes the final path segment once. For example, a logical
ID of `a/b` becomes `a%2Fb` in the URL, while a literal `a%2Fb` becomes
`a%252Fb`. `getAbsoluteUrl` joins relative paths with one slash.
