# godot-rendezvous

Join codes for Godot multiplayer. One player hosts and gets a short code (`K7Q·XPM`); the others type it in. No IP
addresses, no port forwarding.

A small server on Cloudflare (a Worker and a Durable Object per room) introduces the players and hands out relay
credentials. The match itself runs over WebRTC, directly between the players when their routers allow it, and through
Cloudflare's TURN relay when they don't. Godot's `SceneMultiplayer` sits on top as usual, so RPCs and
`peer_connected` work as with ENet.

```
host ──wss /v1/<game>/host──▶ Worker ──▶ Room "<game>/<code>" (Durable Object)
   ◀── {t: room, code, id: 1, ice}                │
player ──wss /v1/<game>/join/<code>──────────────▶│ ── {t: peer, id: 2} ──▶ host
   ◀── {t: welcome, id: 2, ice}                   │
host ◀──── offer / answer / candidates, relayed by peer id ────▶ player
host ◀═════════ the match: WebRTC (direct, or Cloudflare TURN) ═════════▶ player
```

- `addons/rendezvous/`: the Godot client (`Rendezvous`, and `SplitPeer` for messages over WebRTC's limit; MIT). Copy
  it into a game.
- `worker/`: the server (TypeScript, Cloudflare Workers).
- `tests/`: the client against the server, two players in one Godot process.

## Using it in a Godot game

1. Copy `addons/rendezvous/` into the game.
2. Desktop builds need Godot's [webrtc-native](https://github.com/godotengine/webrtc-native) extension (MIT):
   `tools/fetch-webrtc.sh` puts version 1.2.2 in `addons/webrtc_native/`, checked against its SHA-256 (copy the
   script into the game, or the folder it makes). Web exports have WebRTC built in.
3. Add the game's id to `GAMES` in `worker/wrangler.jsonc`.

```gdscript
var r := Rendezvous.new()
r.server = "wss://rendezvous.example.com"
r.game = "mygame"
r.version = str(ProjectSettings.get_setting("application/config/version"))
add_child(r)  # sets this branch's multiplayer.multiplayer_peer
r.code_ready.connect(func(code: String): $Code.text = code)  # the host shows this
r.linked.connect(func(id: int): print("linked with ", id))
r.failed.connect(func(why: String, detail: Dictionary): print("can't: ", why))
r.host(2)          # or, on the other computer: r.join("K7Q-XPM")
# ... once everyone is in:
r.close()          # the room and its code go; the match goes on
```

`failed` says why: `unreachable` (the server), `no-room` (no host with that code), `version` (the host runs
`detail.host_version`; leave `version` empty to skip the check), `full`, `closed` (the host left before the link was
up), `timeout`, `no-webrtc` (the extension is missing). `step` reports progress for a status line: `room`, `found`,
`linking`, `linked`.

A host that keeps its room open through the match (so a player who drops can come back by the same code) hears
`room_ended` if the room goes while players are linked (its 6 hours up, or the server lost the host's socket): the
links stay up, but the code no longer works. A player whose own line to the server drops, while their link to the host
holds, stays in the match.

A WebRTC data channel loses a message over about 256 KB. A game that sends more in one RPC (a saved world, a map)
can wrap the peer in `SplitPeer` (`addons/rendezvous/split_peer.gd`), which sends reliable messages in 64 KB parts and
puts them together at the other end; the other side must wrap its peer too. Set `attach` off and attach it yourself
once the peer is made:

```gdscript
r.attach = false
var wrap := func() -> void: multiplayer.multiplayer_peer = SplitPeer.new(r.peer)
r.code_ready.connect(func(_code: String) -> void: wrap.call())  # the host
r.step.connect(func(what: String, _id: int) -> void:
	if what == "found":  # a player
		wrap.call())
```

`SplitPeer.new(peer, largest)` throws away a message put together past `largest` bytes (16 MiB unless given).

The host is peer 1. A room holds 2–16 players, the host included (`r.host(4)` for four). The players form a star:
each links to the host, and SceneMultiplayer passes messages between players through the host by itself (its
`server_relay`), which suits a game where the host runs the match. The host's connection carries everyone's
traffic, so with many players or a lot of data per player, the host's upload is the limit.
Players hear of each other from the host a moment after each links: before a player sends to another player, wait
until that one is in `multiplayer.get_peers()` (or for `multiplayer.peer_connected`).

## Running the server

On a Cloudflare account (the free plan is enough: Workers, Durable Objects and 1,000 GB of TURN a month are free):

```bash
cd worker
pnpm install
pnpm wrangler login
pnpm wrangler deploy
```

For the relay, create a TURN key (Cloudflare dashboard → Realtime → TURN Server → Create) and give the Worker its ID
and secret. They are secrets: they go to Cloudflare, never into this repository.

```bash
pnpm wrangler secret put TURN_KEY_ID
pnpm wrangler secret put TURN_KEY_API_TOKEN
```

Without them the Worker hands out STUN only: players link directly where their routers allow it, but there is no
relay. Each player's TURN credentials expire after 48 hours, Cloudflare's longest, so a relayed match can go on
long after its room has gone. To give the Worker its own name (`rendezvous.example.com`),
add a custom domain to it in the Cloudflare dashboard.

Locally: `pnpm dev` serves it on `ws://127.0.0.1:8787`.

## Protocol

WebSocket, one JSON object per message.

| Server → client | |
| --- | --- |
| `{t: "room", code, id: 1, players, ice}` | The host's room is open. `ice`: STUN and (with the TURN key) TURN servers for `WebRTCPeerConnection.initialize`. |
| `{t: "welcome", code, id, players, ice}` | A player is in, as peer `id`. |
| `{t: "peer", id}` | To the host: peer `id` came in. The host sends it an offer. |
| `{t: "offer" \| "answer" \| "candidate", from, ...}` | Relayed from peer `from`. |
| `{t: "left", id}` | To the host: peer `id` left the room. |
| `{t: "closed"}` | The room ended (its host left, or 6 hours went by). |
| `{t: "error", why, host_version?}` | Turned away, then closed with code 4000 and `why` as the reason (`version:<host's version>`). |

Clients send `{t: "offer" | "answer" | "candidate", to, ...}`: players only to the host, the host to any player.
Nothing else is passed on, and nothing over 16 KB.

## Privacy

The server sees the IP addresses of the players who use it: it needs them to link players. It keeps nothing once a
room ends. A room ends when its host leaves, or after 6 hours at the most. Cloudflare's logs follow Cloudflare's
policies.

## Tests

```bash
cd worker && pnpm test && pnpm check          # the server, in Cloudflare's runtime
tools/fetch-webrtc.sh && (cd worker && pnpm dev) &
godot --headless --path . --import && godot --headless --path . -s tests/rendezvous_test.gd
```

CI runs both on every push.

## Licence

MIT. webrtc-native, fetched by `tools/fetch-webrtc.sh`, is MIT too, with its own dependencies' licences in its folder.
