import type { IClient } from "@fluidframework/driver-definitions";
import { describe, expect, it } from "vitest";

import { createFloodgateAudienceMember } from "../src/client.js";

const client: IClient = {
	details: { capabilities: { interactive: true } },
	permission: [],
	scopes: [],
	user: { id: "peer" },
	mode: "write",
};

describe("Floodgate audience members", () => {
	it("uses a standard IUser id when no display name is supplied", () => {
		expect(createFloodgateAudienceMember(client)).toEqual({
			id: "peer",
			name: "peer",
			connections: [],
		});
	});

	it("preserves a supplied display name", () => {
		const user = { id: "peer", name: "Peer Name" };
		expect(
			createFloodgateAudienceMember({
				...client,
				user,
			}).name,
		).toBe("Peer Name");
	});

	it("uses the id when a peer supplies a non-string display name", () => {
		const user = { id: "peer", name: 42 };
		expect(
			createFloodgateAudienceMember({
				...client,
				user,
			}).name,
		).toBe("peer");
	});

	it.each([undefined, null, 42, ""])("rejects an invalid peer id %s", (id) => {
		expect(() =>
			createFloodgateAudienceMember({
				...client,
				user: JSON.parse(JSON.stringify({ id })) as IClient["user"],
			}),
		).toThrow("nonempty string id");
	});
});
