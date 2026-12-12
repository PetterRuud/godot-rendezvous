// godot-rendezvous: join codes and WebRTC signalling for Godot games, on Cloudflare Workers and Durable Objects.
//
//   wss://<host>/v1/<game>/host?version=<v>&players=<n>   a host opens a room and gets its code
//   wss://<host>/v1/<game>/join/<code>?version=<v>       a player joins it
//
// The protocol is in README.md. Each code is one Room (a Durable Object named "<game>/<code>").

import { CODE_TRIES, gameAllowed, newCode, normalizeCode } from "./codes";
import { REFUSED, Room, type RoomEnv } from "./room";

export { Room };

const ROUTE = /^\/v1\/([^/]+)\/(host|join)(?:\/([^/]+))?\/?$/;

export interface Env extends RoomEnv {
	/** Games that may open rooms, comma-separated; "*" for any. */
	GAMES: string;
}

export default {
	async fetch(request: Request, env: Env): Promise<Response> {
		const url = new URL(request.url);
		if (url.pathname === "/" || url.pathname === "/health") {
			return new Response("godot-rendezvous\n");
		}
		const route = ROUTE.exec(url.pathname);
		if (!route || !gameAllowed(env, route[1])) {
			return new Response("Not found.\n", { status: 404 });
		}
		if (request.headers.get("Upgrade") !== "websocket") {
			return new Response("This is a WebSocket endpoint.\n", { status: 426, headers: { Upgrade: "websocket" } });
		}
		const [, game, action, typed] = route;
		if (action === "host") {
			for (let i = 0; i < CODE_TRIES; i++) {
				const code = newCode();
				const response = await forward(env, request, game, code, "host");
				if (response.status !== 409) {
					return response;
				}
			}
			return new Response("No free code, try again.\n", { status: 503 });
		}
		const code = normalizeCode(typed ?? "");
		if (!code) {
			return refuse("no-room");
		}
		return forward(env, request, game, code, "guest");
	},
} satisfies ExportedHandler<Env>;

function forward(env: Env, request: Request, game: string, code: string, role: string): Promise<Response> {
	const url = new URL(request.url);
	url.searchParams.set("role", role);
	url.searchParams.set("game", game);
	url.searchParams.set("code", code);
	return env.ROOMS.getByName(`${game}/${code}`).fetch(new Request(url, request));
}

/** A WebSocket that only says why, then closes: what a code that isn't one gets, without a room behind it. */
function refuse(why: string): Response {
	const [client, server] = Object.values(new WebSocketPair());
	server.accept();
	server.send(JSON.stringify({ t: "error", why }));
	server.close(REFUSED, why);
	return new Response(null, { status: 101, webSocket: client });
}
