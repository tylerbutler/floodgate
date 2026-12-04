import type { ITokenProvider } from "@fluidframework/routerlicious-driver";
import { RouterliciousDocumentServiceFactory } from "@fluidframework/routerlicious-driver/internal";
import { describe, expect, it, vi } from "vitest";

import {
	createFloodgateClientAdapter,
	createFloodgateResolvedUrl,
	type FloodgateDriverPolicies,
	FloodgateUrlResolver,
	resolveFloodgateDriverPolicies,
} from "../src/index.js";

const tokenProvider: ITokenProvider = {
	fetchOrdererToken: async () => ({ jwt: "test-token" }),
	fetchStorageToken: async () => ({ jwt: "test-token" }),
};

describe("Floodgate client adapter", () => {
	it("builds Routerlicious endpoints for Floodgate", () => {
		const resolvedUrl = createFloodgateResolvedUrl(
			{
				httpUrl: "http://localhost:3000/",
				socketUrl: "http://localhost:3000/",
				tenantId: "tenant-a",
			},
			"document-a",
		);

		expect(resolvedUrl.id).toBe("document-a");
		expect(resolvedUrl.endpoints["ordererUrl"]).toBe("http://localhost:3000");
		expect(resolvedUrl.endpoints["deltaStreamUrl"]).toBe(
			"http://localhost:3000",
		);
		expect(resolvedUrl.endpoints["deltaStorageUrl"]).toBe(
			"http://localhost:3000/documents/tenant-a/document-a/deltas",
		);
		expect(resolvedUrl.endpoints["storageUrl"]).toBe(
			"http://localhost:3000/repos/tenant-a",
		);
	});

	it("creates an official Routerlicious document service factory", () => {
		const adapter = createFloodgateClientAdapter({
			httpUrl: "http://localhost:3000",
			tokenProvider,
		});

		expect(adapter.documentServiceFactory).toBeInstanceOf(
			RouterliciousDocumentServiceFactory,
		);
		expect(adapter.createResolvedUrl("doc").id).toBe("doc");
	});

	it("never enables whole-summary upload, which Floodgate does not serve", () => {
		// A widened (non-literal) argument sidesteps excess-property checking, so
		// this is what a caller can actually smuggle in at runtime.
		const smuggled = { enableDiscovery: true, enableWholeSummaryUpload: true };
		const widened: FloodgateDriverPolicies = smuggled;

		expect(resolveFloodgateDriverPolicies(widened)).toStrictEqual({
			enableDiscovery: true,
			enableLongPollingDowngrade: false,
			enableRestLess: true,
			enableWholeSummaryUpload: false,
		});
		expect(resolveFloodgateDriverPolicies()).toStrictEqual({
			enableDiscovery: false,
			enableLongPollingDowngrade: false,
			enableRestLess: true,
			enableWholeSummaryUpload: false,
		});
	});

	it("rejects an empty service URL", () => {
		expect(() =>
			createFloodgateResolvedUrl({ httpUrl: " " }, "document-a"),
		).toThrow("Floodgate httpUrl must not be empty");
	});

	it("rejects empty tenant and document IDs", async () => {
		expect(() =>
			createFloodgateResolvedUrl(
				{ httpUrl: "http://localhost:3000", tenantId: "" },
				"doc",
			),
		).toThrow("tenantId must not be empty");
		expect(() =>
			createFloodgateResolvedUrl({ httpUrl: "http://localhost:3000" }, ""),
		).toThrow("documentId must not be empty");
		const resolver = new FloodgateUrlResolver({
			httpUrl: "http://localhost:3000",
		});
		await expect(resolver.resolve({ url: "?query#fragment" })).rejects.toThrow(
			"Unable to resolve",
		);
	});

	it.each([
		"/fluid/doc-1?foo=1#section",
		"doc-1?foo=1",
		"/fluid/doc-1#section",
		"http://localhost:3000/fluid/doc-1?foo=1#section",
		"http://localhost:3000/fluid/doc%2D1",
	])("resolves the document segment from %s", async (url) => {
		const resolver = new FloodgateUrlResolver({
			httpUrl: "http://localhost:3000",
		});
		expect((await resolver.resolve({ url })).id).toBe("doc-1");
	});

	it.each([
		".",
		"..",
		"a/b",
		"literal%2F",
		"a:b",
		"\u6587\u66f8",
	])("rejects IDs the driver cannot preserve: %s", (id) => {
		const httpUrl = "http://localhost:3000";
		expect(() =>
			new FloodgateUrlResolver({ httpUrl }).createRequestForDocument(id),
		).toThrow("Floodgate documentId");
		expect(() =>
			new FloodgateUrlResolver({
				httpUrl,
				tenantId: id,
			}).createCreateNewRequest(),
		).toThrow("Floodgate tenantId");
	});

	it.each([
		".",
		"..",
		"%2e",
		".%2E",
		"a%2Fb",
	])("rejects unsupported document segments in absolute URLs: %s", async (segment) => {
		const httpUrl = "http://localhost:3000";
		const resolver = new FloodgateUrlResolver({ httpUrl });
		await expect(
			resolver.resolve({ url: `${httpUrl}/fluid/${segment}?x=1` }),
		).rejects.toThrow("Floodgate documentId");
	});

	it("passes logical IDs to both token fetchers through the official driver", async () => {
		const fetchOrdererToken = vi.fn(tokenProvider.fetchOrdererToken);
		const fetchStorageToken = vi.fn(tokenProvider.fetchStorageToken);
		const adapter = createFloodgateClientAdapter({
			httpUrl: "http://localhost:3000",
			tenantId: "team_1",
			tokenProvider: { fetchOrdererToken, fetchStorageToken },
		});
		const id = "doc.v1-~";
		const request = adapter.urlResolver.createRequestForDocument(id);
		const resolved = await adapter.urlResolver.resolve(request);
		expect(resolved.id).toBe(id);
		const service =
			await adapter.documentServiceFactory.createDocumentService(resolved);
		service.dispose();
		expect(fetchOrdererToken.mock.calls[0]?.slice(0, 2)).toEqual([
			"team_1",
			id,
		]);
		expect(fetchStorageToken.mock.calls[0]?.slice(0, 2)).toEqual([
			"team_1",
			id,
		]);
	});

	it.each([
		"path",
		"/path",
		"///path",
	])("joins relative path %s with one slash", async (relative) => {
		const resolver = new FloodgateUrlResolver({
			httpUrl: "http://localhost:3000",
		});
		const resolved = createFloodgateResolvedUrl(
			{ httpUrl: "http://localhost:3000" },
			"doc",
		);
		expect(await resolver.getAbsoluteUrl(resolved, relative)).toBe(
			`${resolved.url}/path`,
		);
		expect(await resolver.getAbsoluteUrl(resolved, "")).toBe(resolved.url);
	});

	it("resolves create and existing document requests", async () => {
		const resolver = new FloodgateUrlResolver({
			httpUrl: "http://localhost:3000/",
			tenantId: "tenant-a",
		});

		const createRequest = resolver.createCreateNewRequest();
		expect(createRequest.url).toBe("http://localhost:3000/tenant-a/new");
		expect((await resolver.resolve(createRequest)).id).toBe("new");

		const existingRequest = resolver.createRequestForDocument("document-a");
		expect((await resolver.resolve(existingRequest)).id).toBe("document-a");
	});
});
