import { afterEach, describe, expect, it, vi } from "vitest";
import { STUN, TURN_TTL_SECONDS, iceServers } from "../src/ice";

afterEach(() => vi.restoreAllMocks());

describe("ICE servers", () => {
	it("are Cloudflare's STUN alone without the TURN secrets", async () => {
		const spy = vi.spyOn(globalThis, "fetch");
		expect(await iceServers({})).toEqual([STUN]);
		expect(spy).not.toHaveBeenCalled();
	});

	it("come with short-lived TURN credentials from the key, which stays here", async () => {
		const turn = { urls: ["turn:turn.cloudflare.com:3478?transport=udp"], username: "u", credential: "c" };
		const spy = vi.spyOn(globalThis, "fetch").mockResolvedValue(Response.json({ iceServers: [STUN, turn] }, { status: 201 }));
		expect(await iceServers({ TURN_KEY_ID: "key", TURN_KEY_API_TOKEN: "secret" })).toEqual([STUN, turn]);
		const [url, init] = spy.mock.calls[0] as [string, RequestInit];
		expect(url).toBe("https://rtc.live.cloudflare.com/v1/turn/keys/key/credentials/generate-ice-servers");
		expect((init.headers as Record<string, string>).Authorization).toBe("Bearer secret");
		expect(JSON.parse(String(init.body))).toEqual({ ttl: TURN_TTL_SECONDS });
	});

	it("fall back to STUN when Cloudflare won't make credentials", async () => {
		vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("no", { status: 401 }));
		vi.spyOn(console, "warn").mockImplementation(() => {});
		expect(await iceServers({ TURN_KEY_ID: "key", TURN_KEY_API_TOKEN: "wrong" })).toEqual([STUN]);
	});
});
