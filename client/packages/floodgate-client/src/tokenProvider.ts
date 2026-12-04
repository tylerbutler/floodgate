/**
 * Token provider for Floodgate remote authentication.
 */

import type {
	ITokenProvider,
	ITokenResponse,
} from "@fluidframework/routerlicious-driver";

/**
 * User identity returned by the Floodgate token-mint endpoint.
 *
 * @public
 */
export interface FloodgateIdentity {
	readonly id: string;
	readonly name: string;
}

interface MintedToken {
	readonly jwt: string;
	readonly user: FloodgateIdentity;
}

/**
 * Token provider that fetches JWTs from the Floodgate `POST /api/tenants/:tenant/token-mint` endpoint.
 *
 * @remarks
 * Caches tokens until one minute before server-reported expiry and honors the
 * Routerlicious `refresh` flag. Concurrent calls for the same tenant and
 * document share one pending request, including refresh calls. Failed requests
 * clear the resolved identity and can be retried on the next call.
 *
 * @example
 * ```typescript
 * const tokenProvider = new RemoteFloodgateTokenProvider(
 *   "http://localhost:3000/api/tenants/fluid/token-mint",
 *   process.env.FLOODGATE_TOKEN_MINT_SECRET,
 * );
 * const user = await tokenProvider.resolveUser("fluid");
 * const client = new FloodgateClient({
 *   connection: { httpUrl: "http://localhost:3000", tenantId: "fluid", tokenProvider, user },
 * });
 * ```
 *
 * @public
 */
export class RemoteFloodgateTokenProvider implements ITokenProvider {
	private readonly tokenEndpoint: string;
	private readonly authCredential: string;
	private readonly cache = new Map<
		string,
		{ token: MintedToken; expiresAt: number }
	>();
	private readonly inFlight = new Map<string, Promise<MintedToken>>();
	private _resolvedUser: FloodgateIdentity | undefined;

	/**
	 * @param tokenEndpoint - Full URL to the token-mint endpoint, e.g.
	 *   `http://localhost:3000/api/tenants/fluid/token-mint`
	 * @param authCredential - Bearer credential (`FLOODGATE_TOKEN_MINT_SECRET`)
	 */
	public constructor(tokenEndpoint: string, authCredential: string) {
		this.tokenEndpoint = tokenEndpoint;
		this.authCredential = authCredential;
	}

	/** Fetches a JWT for orderer operations. */
	public async fetchOrdererToken(
		tenantId: string,
		documentId?: string,
		refresh?: boolean,
	): Promise<ITokenResponse> {
		const { jwt } = await this.fetchToken(tenantId, documentId ?? "", refresh);
		return { jwt };
	}

	/** Fetches a JWT for storage operations. */
	public async fetchStorageToken(
		tenantId: string,
		documentId: string,
		refresh?: boolean,
	): Promise<ITokenResponse> {
		const { jwt } = await this.fetchToken(tenantId, documentId, refresh);
		return { jwt };
	}

	/** Last validated server identity; undefined before a successful fetch or after a failure. */
	public get resolvedUser(): FloodgateIdentity | undefined {
		return this._resolvedUser;
	}

	/**
	 * Forces a token fetch and returns the server-resolved user identity.
	 * Call this before constructing {@link FloodgateClient} when user info is needed upfront.
	 *
	 * @param tenantId - The tenant ID
	 * @param documentId - Optional document ID included in the request body (defaults to `""`)
	 */
	public async resolveUser(
		tenantId: string,
		documentId = "",
	): Promise<FloodgateIdentity> {
		const { user } = await this.fetchToken(tenantId, documentId, true);
		return user;
	}

	private async fetchToken(
		tenantId: string,
		documentId: string,
		refresh?: boolean,
	): Promise<MintedToken> {
		const cacheKey = JSON.stringify([tenantId, documentId]);
		this.pruneExpiredTokens();

		const pending = this.inFlight.get(cacheKey);
		if (pending !== undefined) {
			return pending;
		}

		if (!refresh) {
			const cached = this.cache.get(cacheKey);
			if (cached !== undefined && cached.expiresAt > Date.now()) {
				return cached.token;
			}
		}

		this.cache.delete(cacheKey);
		const request = this.requestToken(tenantId, documentId, cacheKey)
			.catch((error: unknown) => {
				this._resolvedUser = undefined;
				throw error;
			})
			.finally(() => {
				this.inFlight.delete(cacheKey);
			});
		this.inFlight.set(cacheKey, request);
		return request;
	}

	private pruneExpiredTokens(): void {
		const now = Date.now();
		for (const [key, cached] of this.cache) {
			if (cached.expiresAt <= now) {
				this.cache.delete(key);
			}
		}
	}

	private async requestToken(
		tenantId: string,
		documentId: string,
		cacheKey: string,
	): Promise<MintedToken> {
		const response = await fetch(this.tokenEndpoint, {
			method: "POST",
			headers: {
				"Content-Type": "application/json",
				Authorization: `Bearer ${this.authCredential}`,
			},
			body: JSON.stringify({ tenantId, documentId }),
		});

		if (!response.ok) {
			throw new Error(
				`Floodgate token-mint request failed: ${response.status} ${response.statusText}`,
			);
		}

		const data = (await response.json()) as Record<string, unknown>;

		if (typeof data["jwt"] !== "string") {
			throw new Error(
				"Floodgate token-mint response is missing required 'jwt' field.",
			);
		}

		// user is required on every successful response
		const rawUser = data["user"];
		if (rawUser === undefined || rawUser === null) {
			throw new Error(
				"Floodgate token-mint response is missing required 'user' field.",
			);
		}
		const u = rawUser as Partial<{ id: unknown; name: unknown }>;
		if (typeof u.id !== "string" || typeof u.name !== "string") {
			throw new Error(
				"Floodgate token-mint response 'user' field has unexpected shape.",
			);
		}
		const user: FloodgateIdentity = { id: u.id, name: u.name };

		// expiresIn must be a finite positive number
		const rawExpiresIn = data["expiresIn"];
		if (
			typeof rawExpiresIn !== "number" ||
			!Number.isFinite(rawExpiresIn) ||
			rawExpiresIn <= 0
		) {
			throw new Error(
				"Floodgate token-mint response 'expiresIn' must be a finite positive number.",
			);
		}

		// All validations passed — apply state atomically
		const token = { jwt: data["jwt"], user };
		this._resolvedUser = user;
		this.pruneExpiredTokens();
		const expiresAt = Date.now() + rawExpiresIn * 1000 - 60_000;
		if (expiresAt > Date.now()) {
			this.cache.set(cacheKey, { token, expiresAt });
		}

		return token;
	}
}
