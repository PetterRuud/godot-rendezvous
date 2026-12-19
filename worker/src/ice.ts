// The ICE servers a peer connects with: Cloudflare's STUN for direct links, and, when the TURN key is set, short-lived
// TURN credentials for the relay. The key never leaves the Worker; the credentials expire after TURN_TTL_SECONDS.

export interface IceServer {
	urls: string[];
	username?: string;
	credential?: string;
}

export interface IceEnv {
	TURN_KEY_ID?: string;
	TURN_KEY_API_TOKEN?: string;
}

/**
 * Cloudflare's longest (48 hours, its TURN FAQ). A relayed link refreshes its allocation with these credentials, so
 * they must outlast the match, which goes on over its links after the room's 6 hours; copied credentials still stop
 * working within two days.
 */
export const TURN_TTL_SECONDS = 48 * 60 * 60;
export const STUN: IceServer = { urls: ["stun:stun.cloudflare.com:3478", "stun:stun.cloudflare.com:443"] };

export async function iceServers(env: IceEnv): Promise<IceServer[]> {
	if (!env.TURN_KEY_ID || !env.TURN_KEY_API_TOKEN) {
		return [STUN];
	}
	const response = await fetch(
		`https://rtc.live.cloudflare.com/v1/turn/keys/${env.TURN_KEY_ID}/credentials/generate-ice-servers`,
		{
			method: "POST",
			headers: { Authorization: `Bearer ${env.TURN_KEY_API_TOKEN}`, "Content-Type": "application/json" },
			body: JSON.stringify({ ttl: TURN_TTL_SECONDS }),
		},
	);
	if (!response.ok) {
		// Without the relay, players behind strict routers can't link, but everyone else still can.
		console.warn(`TURN credentials failed: ${response.status}`);
		return [STUN];
	}
	const body = (await response.json()) as { iceServers?: IceServer[] };
	return body.iceServers?.length ? body.iceServers : [STUN];
}
