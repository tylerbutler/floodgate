import type { ITokenProvider } from "@fluidframework/routerlicious-driver";
import { RouterliciousDocumentServiceFactory } from "@fluidframework/routerlicious-driver/internal";
import { describe, expect, it } from "vitest";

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
	])("strips query and fragment from %s", async (url) => {
		const resolver = new FloodgateUrlResolver({
			httpUrl: "http://localhost:3000",
		});
		expect((await resolver.resolve({ url })).id).toBe("doc-1");
	});

	it.each([
		"doc /?#:%2F",
		"literal%25",
		"a/b",
		"\u6587\u66f8",
	])("encodes segments once and preserves the logical ID %s on round trips", async (documentId) => {
		const connection = {
			httpUrl: "http://localhost:3000",
			tenantId: "tenant /?#:%2F",
		};
		const resolver = new FloodgateUrlResolver(connection);
		const tenant = encodeURIComponent(connection.tenantId);
		const document = encodeURIComponent(documentId);
		const resolved = createFloodgateResolvedUrl(connection, documentId);
		expect(resolved.id).toBe(documentId);
		expect(resolved.url).toBe(`${connection.httpUrl}/${tenant}/${document}`);
		expect(resolved.endpoints["deltaStorageUrl"]).toBe(
			`${connection.httpUrl}/documents/${tenant}/${document}/deltas`,
		);
		expect(resolved.endpoints["storageUrl"]).toBe(
			`${connection.httpUrl}/repos/${tenant}`,
		);
		expect(
			await resolver.resolve(resolver.createRequestForDocument(documentId)),
		).toEqual(resolved);
		expect(
			(await resolver.resolve(resolver.createCreateNewRequest())).url,
		).toBe(`${connection.httpUrl}/${tenant}/new`);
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
