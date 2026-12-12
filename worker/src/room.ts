// One room: a host waiting for players under a join code, and the WebSockets its players swap their WebRTC offers,
// answers and candidates through. The match itself never comes here: once the peers are linked they talk directly,
// or through Cloudflare's TURN relay. The room ends when its host leaves, or after ROOM_LIFETIME_MS.
//
// WebSockets are accepted with the hibernation API, so an idle room costs nothing while it waits. Everything a woken
// room needs is in storage (the room) or on each socket (its peer id).

import { DurableObject } from "cloudflare:workers";
import { iceServers, type IceEnv } from "./ice";

export interface RoomEnv extends IceEnv {
	ROOMS: DurableObjectNamespace<Room>;
}

/** A room lives this long at the most, whatever its players do. */
export const ROOM_LIFETIME_MS = 6 * 60 * 60 * 1000;
/** Signalling messages are small: an SDP offer is a few kilobytes. */
export const MAX_MESSAGE_BYTES = 16 * 1024;
export const MAX_PLAYERS = 16;
/** The host is always peer 1, as in Godot's WebRTCMultiplayerPeer. */
export const HOST_ID = 1;
/** What a peer may send on to another: the three parts of a WebRTC link. */
const RELAYED = new Set(["offer", "answer", "candidate"]);

interface RoomState {
	game: string;
	code: string;
	version: string;
	players: number;
	nextId: number;
}

interface Attachment {
	id: number;
}

export class Room extends DurableObject<RoomEnv> {
	async fetch(request: Request): Promise<Response> {
		const url = new URL(request.url);
		const role = url.searchParams.get("role");
		if (role === "host" && this.peer(HOST_ID)) {
			return new Response("This code is in use.", { status: 409 });
		}
		const [client, server] = Object.values(new WebSocketPair());
		if (role === "host") {
			const room: RoomState = {
				game: url.searchParams.get("game") ?? "",
				code: url.searchParams.get("code") ?? "",
				version: url.searchParams.get("version") ?? "",
				players: clampPlayers(url.searchParams.get("players")),
				nextId: HOST_ID + 1,
			};
			await this.ctx.storage.put("room", room);
			await this.ctx.storage.setAlarm(Date.now() + ROOM_LIFETIME_MS);
			this.accept(server, HOST_ID);
			send(server, { t: "room", code: room.code, id: HOST_ID, players: room.players, ice: await iceServers(this.env) });
			return new Response(null, { status: 101, webSocket: client });
		}
		const room = await this.ctx.storage.get<RoomState>("room");
		const host = this.peer(HOST_ID);
		const version = url.searchParams.get("version") ?? "";
		if (!room || !host) {
			return refuse(server, client, { why: "no-room" });
		}
		if (room.version && version && room.version !== version) {
			return refuse(server, client, { why: "version", host_version: room.version });
		}
		if (this.ctx.getWebSockets().filter((ws) => ws.readyState === WebSocket.OPEN).length >= room.players) {
			return refuse(server, client, { why: "full" });
		}
		const id = room.nextId;
		room.nextId += 1;
		await this.ctx.storage.put("room", room);
		this.accept(server, id);
		send(server, { t: "welcome", code: room.code, id, players: room.players, ice: await iceServers(this.env) });
		send(host, { t: "peer", id });
		return new Response(null, { status: 101, webSocket: client });
	}

	async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
		const from = (ws.deserializeAttachment() as Attachment | null)?.id;
		const text = typeof message === "string" ? message : new TextDecoder().decode(message);
		if (!from || text.length > MAX_MESSAGE_BYTES) {
			return;
		}
		let msg: Record<string, unknown>;
		try {
			msg = JSON.parse(text);
		} catch {
			return;
		}
		const to = Number(msg.to);
		// Guests only ever talk to the host; the host talks to each guest.
		if (!RELAYED.has(String(msg.t)) || !Number.isInteger(to) || to === from || (from !== HOST_ID && to !== HOST_ID)) {
			return;
		}
		const target = this.peer(to);
		if (target) {
			delete msg.to;
			send(target, { ...msg, from });
		}
	}

	async webSocketClose(ws: WebSocket, code: number, reason: string): Promise<void> {
		// Complete the closing handshake (a code from the client's side is echoed back).
		if (code >= 1000 && code < 5000 && ![1004, 1005, 1006, 1015].includes(code)) {
			ws.close(code, reason);
		} else {
			ws.close();
		}
		await this.left(ws);
	}

	async webSocketError(ws: WebSocket): Promise<void> {
		await this.left(ws);
	}

	/** The room's time is up: everyone goes, and nothing is kept. */
	async alarm(): Promise<void> {
		await this.end();
	}

	private accept(ws: WebSocket, id: number): void {
		this.ctx.acceptWebSocket(ws, [`peer:${id}`]);
		ws.serializeAttachment({ id } satisfies Attachment);
	}

	/** The open socket of peer `id`, if it's here. */
	private peer(id: number): WebSocket | undefined {
		return this.ctx.getWebSockets(`peer:${id}`).find((ws) => ws.readyState === WebSocket.OPEN);
	}

	private async left(ws: WebSocket): Promise<void> {
		const id = (ws.deserializeAttachment() as Attachment | null)?.id;
		if (id === HOST_ID) {
			await this.end();
			return;
		}
		const host = this.peer(HOST_ID);
		if (id && host) {
			send(host, { t: "left", id });
		}
	}

	/** The host left or the time ran out: the guests are told, the room and its code go. */
	private async end(): Promise<void> {
		for (const ws of this.ctx.getWebSockets()) {
			if (ws.readyState === WebSocket.OPEN) {
				send(ws, { t: "closed" });
				ws.close(1000, "The room closed.");
			}
		}
		await this.ctx.storage.deleteAlarm();
		await this.ctx.storage.deleteAll();
	}
}

function clampPlayers(value: string | null): number {
	const n = Number(value ?? 2);
	return Number.isInteger(n) ? Math.min(Math.max(n, 2), MAX_PLAYERS) : 2;
}

function send(ws: WebSocket, msg: Record<string, unknown>): void {
	ws.send(JSON.stringify(msg));
}

/** Accepts the socket only to say why the player can't come in, then closes it. */
function refuse(server: WebSocket, client: WebSocket, error: Record<string, unknown>): Response {
	server.accept();
	send(server, { t: "error", ...error });
	server.close(REFUSED, closeReason(error));
	return new Response(null, { status: 101, webSocket: client });
}

/** The close code of a socket turned away; its reason is `closeReason`. */
export const REFUSED = 4000;

/** Why, in the close frame too ("version:<host's version>"): a client may close before reading the message. */
export function closeReason(error: Record<string, unknown>): string {
	return error.why === "version" ? `version:${error.host_version}` : String(error.why);
}
