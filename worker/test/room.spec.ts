import { env, exports } from "cloudflare:workers";
import { evictDurableObject, runDurableObjectAlarm } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { CODE_ALPHABET, CODE_LENGTH, normalizeCode } from "../src/codes";
import { MAX_MESSAGE_BYTES } from "../src/room";

type Msg = Record<string, any>;

/** A WebSocket client of the Worker: what it was sent, in order, and whether it was closed. */
class Client {
	private inbox: Msg[] = [];
	private waiting: ((m: Msg) => void)[] = [];
	closed = false;
	closeCode = 0;
	closeReason = "";

	constructor(readonly ws: WebSocket) {
		ws.accept();
		ws.addEventListener("message", (e) => {
			const msg = JSON.parse(String(e.data));
			const w = this.waiting.shift();
			w ? w(msg) : this.inbox.push(msg);
		});
		ws.addEventListener("close", (e) => {
			this.closed = true;
			this.closeCode = e.code;
			this.closeReason = e.reason;
		});
	}

	next(): Promise<Msg> {
		const m = this.inbox.shift();
		if (m) {
			return Promise.resolve(m);
		}
		return new Promise((resolve, reject) => {
			this.waiting.push(resolve);
			setTimeout(() => reject(new Error("no message")), 2000);
		});
	}

	send(msg: Msg): void {
		this.ws.send(JSON.stringify(msg));
	}

	pending(): number {
		return this.inbox.length;
	}
}

async function connect(path: string): Promise<Client> {
	const res = await exports.default.fetch(`http://rendezvous.test${path}`, { headers: { Upgrade: "websocket" } });
	expect(res.status).toBe(101);
	return new Client(res.webSocket!);
}

async function host(query = ""): Promise<{ host: Client; code: string; room: Msg }> {
	const h = await connect(`/v1/openfire/host${query}`);
	const room = await h.next();
	return { host: h, code: room.code, room };
}

const tick = () => new Promise((r) => setTimeout(r, 50));

describe("routes", () => {
	it("answers on / and /health", async () => {
		expect(await (await exports.default.fetch("http://rendezvous.test/health")).text()).toBe("godot-rendezvous\n");
	});

	it("knows only the games it was given", async () => {
		const res = await exports.default.fetch("http://rendezvous.test/v1/someothergame/host", { headers: { Upgrade: "websocket" } });
		expect(res.status).toBe(404);
	});

	it("wants a WebSocket", async () => {
		expect((await exports.default.fetch("http://rendezvous.test/v1/openfire/host")).status).toBe(426);
	});
});

describe("codes", () => {
	it("are six letters and digits a person can't mix up", async () => {
		const { code } = await host();
		expect(code).toHaveLength(CODE_LENGTH);
		expect([...code].every((c) => CODE_ALPHABET.includes(c))).toBe(true);
		expect(CODE_ALPHABET).not.toMatch(/[01IO]/);
	});

	it("are read however they're typed", () => {
		expect(normalizeCode("k7q-xpm")).toBe("K7QXPM");
		expect(normalizeCode("K7Q · XPM")).toBe("K7QXPM");
		expect(normalizeCode("K7Q%20XPM")).toBe("K7QXPM");
		expect(normalizeCode("K7QXP")).toBe("");
		expect(normalizeCode("K7QXP0")).toBe("");
	});
});

describe("a room", () => {
	it("gives the host its code, peer id 1 and the ICE servers", async () => {
		const { room } = await host("?players=2");
		expect(room).toMatchObject({ t: "room", id: 1, players: 2 });
		// Without the TURN secrets: Cloudflare's STUN only.
		expect(room.ice).toEqual([{ urls: ["stun:stun.cloudflare.com:3478", "stun:stun.cloudflare.com:443"] }]);
	});

	it("lets a player join by code, in any case, and tells the host", async () => {
		const { host: h, code } = await host();
		const g = await connect(`/v1/openfire/join/${code.toLowerCase().slice(0, 3)}-${code.slice(3)}`);
		expect(await g.next()).toMatchObject({ t: "welcome", id: 2, code });
		expect(await h.next()).toEqual({ t: "peer", id: 2 });
	});

	it("passes offers, answers and candidates between host and player, marked with who sent them", async () => {
		const { host: h, code } = await host();
		const g = await connect(`/v1/openfire/join/${code}`);
		await g.next();
		await h.next();
		h.send({ t: "offer", to: 2, sdp: "v=0 offer" });
		expect(await g.next()).toEqual({ t: "offer", from: 1, sdp: "v=0 offer" });
		g.send({ t: "answer", to: 1, sdp: "v=0 answer" });
		expect(await h.next()).toEqual({ t: "answer", from: 2, sdp: "v=0 answer" });
		g.send({ t: "candidate", to: 1, media: "0", index: 0, name: "candidate:1 1 udp 1 10.0.0.1 9 typ host" });
		expect(await h.next()).toMatchObject({ t: "candidate", from: 2, index: 0 });
	});

	it("passes on nothing else: other types, a player to a player, oversized or broken messages", async () => {
		const { host: h, code } = await host("?players=3");
		const a = await connect(`/v1/openfire/join/${code}`);
		const b = await connect(`/v1/openfire/join/${code}`);
		await a.next();
		await b.next();
		await h.next();
		await h.next();
		a.send({ t: "chat", to: 1, text: "hi" });
		a.send({ t: "offer", to: 3, sdp: "x" });
		a.send({ t: "offer", to: 1, sdp: "x".repeat(MAX_MESSAGE_BYTES) });
		a.ws.send("not json");
		await tick();
		expect(h.pending()).toBe(0);
		expect(b.pending()).toBe(0);
	});

	it("turns away a code nobody hosts, and one that isn't a code", async () => {
		expect(await (await connect("/v1/openfire/join/ABCDEF")).next()).toEqual({ t: "error", why: "no-room" });
		expect(await (await connect("/v1/openfire/join/nope")).next()).toEqual({ t: "error", why: "no-room" });
	});

	it("turns away another version of the game, saying the host's", async () => {
		const { code } = await host("?version=0.1.2");
		const g = await connect(`/v1/openfire/join/${code}?version=0.1.1`);
		expect(await g.next()).toEqual({ t: "error", why: "version", host_version: "0.1.2" });
		await tick();
		// The reason is in the close frame too, for a client that only sees the close.
		expect([g.closeCode, g.closeReason]).toEqual([4000, "version:0.1.2"]);
	});

	it("is full at its number of players", async () => {
		const { code } = await host("?players=2");
		await (await connect(`/v1/openfire/join/${code}`)).next();
		expect(await (await connect(`/v1/openfire/join/${code}`)).next()).toEqual({ t: "error", why: "full" });
	});

	it("tells the host when a player leaves, and lets another come in their place", async () => {
		const { host: h, code } = await host("?players=2");
		const g = await connect(`/v1/openfire/join/${code}`);
		await g.next();
		await h.next();
		g.ws.close(1000, "bye");
		expect(await h.next()).toEqual({ t: "left", id: 2 });
		const again = await connect(`/v1/openfire/join/${code}`);
		expect(await again.next()).toMatchObject({ t: "welcome", id: 3 });
	});

	it("closes when its host leaves: the players are told, and the code is free again", async () => {
		const { host: h, code } = await host();
		const g = await connect(`/v1/openfire/join/${code}`);
		await g.next();
		h.ws.close(1000, "done");
		expect(await g.next()).toEqual({ t: "closed" });
		expect(await (await connect(`/v1/openfire/join/${code}`)).next()).toEqual({ t: "error", why: "no-room" });
	});

	it("ends when its time is up", async () => {
		const { code } = await host();
		const g = await connect(`/v1/openfire/join/${code}`);
		await g.next();
		const stub = env.ROOMS.getByName(`openfire/${code}`);
		expect(await runDurableObjectAlarm(stub)).toBe(true);
		expect(await g.next()).toEqual({ t: "closed" });
	});

	it("keeps its players and their ids through hibernation", async () => {
		const { host: h, code } = await host("?players=3");
		const g = await connect(`/v1/openfire/join/${code}`);
		await g.next();
		await h.next();
		await evictDurableObject(env.ROOMS.getByName(`openfire/${code}`));
		g.send({ t: "offer", to: 1, sdp: "after" });
		expect(await h.next()).toEqual({ t: "offer", from: 2, sdp: "after" });
		const late = await connect(`/v1/openfire/join/${code}`);
		expect(await late.next()).toMatchObject({ t: "welcome", id: 3 });
	});
});
