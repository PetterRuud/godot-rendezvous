## Join codes for Godot multiplayer, through a godot-rendezvous server (Cloudflare Workers; see the repository's
## README). One player hosts and gets a short code; the others join with it. The server only introduces them: the
## match runs over WebRTC, directly between the players, or through Cloudflare's TURN relay when a router won't allow
## that. Desktop builds need Godot's webrtc-native extension; web exports have WebRTC built in.
##
## Put a Rendezvous node anywhere in the branch whose `multiplayer` the match uses, set `server` and `game`, then call
## `host()` or `join(code)`. It sets that branch's `multiplayer.multiplayer_peer` to a WebRTCMultiplayerPeer at once,
## so SceneMultiplayer's own signals (`peer_connected`, `connected_to_server`) and RPCs work as with any other peer.
## The host is peer 1.
##
##     var r := Rendezvous.new()
##     r.server = "wss://rendezvous.example.com"
##     r.game = "mygame"
##     r.version = ProjectSettings.get_setting("application/config/version")
##     add_child(r)
##     r.code_ready.connect(func(code): show_code(code))
##     r.failed.connect(func(why, detail): show_error(why))
##     r.host(2)
##
## Once the players are in, `close()` ends the room; the match goes on without it.
class_name Rendezvous
extends Node

## The host's room is open: give `code` to the other players.
signal code_ready(code: String)
## A step along the way, for a status line: "room" (the host's room is open), "found" (a player found the host's
## room), "linking" (offers and candidates are being swapped), "linked" (a link to `peer_id` is up).
signal step(name: String, peer_id: int)
## The link to another player is up. On the host, once per player.
signal linked(peer_id: int)
## It can't go on. `why`: "unreachable" (the server), "no-room" (no host with that code), "version" (the host runs
## `detail.host_version`), "full", "closed" (the host left before the link was up), "timeout" (no link in
## LINK_TIMEOUT_SEC), "no-webrtc" (this build has no WebRTC: the extension is missing).
signal failed(why: String, detail: Dictionary)
## The room ended while links were up: its time ran out, or the server lost this player's socket. The links stay up,
## but no one else can join with `code` (a host that wants more players opens a new room).
signal room_ended

## How long a link may take once both players are in the room.
const LINK_TIMEOUT_SEC := 20.0
## The close code of a player the server turned away (its reason says why).
const REFUSED := 4000

## The server, like "wss://rendezvous.example.com".
@export var server := ""
## This game's id on the server (lower case letters, digits and dashes).
@export var game := ""
## This build's version. A player with another version is turned away before linking (leave it "" to skip).
@export var version := ""
## Set this branch's `multiplayer.multiplayer_peer` to the WebRTC peer (off: read `peer` and attach it yourself).
@export var attach := true

## The match's multiplayer peer, from `host()` or `join()` on.
var peer: WebRTCMultiplayerPeer
## The room's code (the host's, or the one joined).
var code := ""
## This player's peer id: 1 for the host.
var peer_id := 0

var _ws := WebSocketPeer.new()
var _ice: Array = []
var _links := {}
var _opened := false
var _done := false
var _deadline := 0.0


## True when this build can make WebRTC links.
static func available() -> bool:
	var probe := WebRTCPeerConnection.new()
	var ok := probe.initialize({"iceServers": []}) == OK
	probe.close()
	return ok


## The ICE servers this build can use. Desktop builds (webrtc-native, on libjuice) reach TURN over UDP only, so the
## server's TCP and TLS relay addresses go (they'd only print warnings); browsers keep them all, for networks that
## block UDP. A server left with no address goes too.
static func usable_ice(servers: Array, browser: bool) -> Array:
	if browser:
		return servers
	var out := []
	for s: Dictionary in servers:
		var urls := (s.get("urls", []) as Array).filter(func(u: String) -> bool:
			return not u.begins_with("turns:") and not (u.begins_with("turn:") and u.contains("transport=tcp")))
		if not urls.is_empty():
			var kept := s.duplicate()
			kept["urls"] = urls
			out.append(kept)
	return out


## Opens a room for `players` players in all (2–16, the host too). `code_ready` follows.
func host(players: int = 2) -> void:
	_connect("/v1/%s/host?version=%s&players=%d" % [game.uri_encode(), version.uri_encode(), players])


## Joins the room with `room_code`, as typed (any case, with or without spaces or dashes).
func join(room_code: String) -> void:
	code = room_code
	_connect("/v1/%s/join/%s?version=%s" % [game.uri_encode(), room_code.strip_edges().uri_encode(), version.uri_encode()])


## Leaves the room. The links already up stay up; the host's room (and its code) goes.
func close() -> void:
	_done = true
	if _ws.get_ready_state() in [WebSocketPeer.STATE_OPEN, WebSocketPeer.STATE_CONNECTING]:
		_ws.close(1000, "done")


func _connect(path: String) -> void:
	if not available():
		_fail("no-webrtc")
		return
	_done = false
	_opened = false
	if _ws.connect_to_url(server.trim_suffix("/") + path) != OK:
		_fail("unreachable")


func _process(_delta: float) -> void:
	if _done:
		return
	_ws.poll()
	var state := _ws.get_ready_state()
	if state == WebSocketPeer.STATE_OPEN:
		_opened = true
	# Read what came in whatever the state: a server turning a player away says why and closes at once.
	while _ws.get_available_packet_count() > 0 and not _done:
		_opened = true
		var msg: Variant = JSON.parse_string(_ws.get_packet().get_string_from_utf8())
		if msg is Dictionary:
			_on_message(msg)
	match state:
		WebSocketPeer.STATE_CLOSED:
			# Once a link is up, the room closing (its host done with it, or its time up) is just the end of the
			# introductions: the match goes on.
			if _any_linked():
				var ended := not _done
				_done = true
				if ended:
					room_ended.emit()
			elif not _done and _ws.get_close_code() == REFUSED:
				# Turned away: why is in the close frame ("no-room", "full", "version:<host's version>").
				var why := _ws.get_close_reason().get_slice(":", 0)
				var detail := {"host_version": _ws.get_close_reason().get_slice(":", 1)} if why == "version" else {}
				_fail(why, detail)
			elif not _done:
				_fail("unreachable" if not _opened else "closed")
	if _deadline > 0.0 and Time.get_ticks_msec() / 1000.0 > _deadline and not _done:
		_fail("timeout")


func _on_message(msg: Dictionary) -> void:
	match str(msg.get("t", "")):
		"room":
			code = str(msg["code"])
			peer_id = 1
			_ice = usable_ice(msg.get("ice", []), OS.has_feature("web"))
			_make_peer()
			code_ready.emit(code)
			step.emit("room", 0)
		"welcome":
			code = str(msg["code"])
			peer_id = int(msg["id"])
			_ice = usable_ice(msg.get("ice", []), OS.has_feature("web"))
			_make_peer()
			step.emit("found", 1)
			_link(1)
			_deadline = Time.get_ticks_msec() / 1000.0 + LINK_TIMEOUT_SEC
		"peer":
			var id := int(msg["id"])
			_link(id)
			(_links[id] as WebRTCPeerConnection).create_offer()
			step.emit("linking", id)
		"offer", "answer":
			var from := int(msg.get("from", 0))
			if _links.has(from):
				(_links[from] as WebRTCPeerConnection).set_remote_description(str(msg["t"]), str(msg.get("sdp", "")))
				step.emit("linking", from)
		"candidate":
			var from := int(msg.get("from", 0))
			if _links.has(from):
				(_links[from] as WebRTCPeerConnection).add_ice_candidate(str(msg.get("media", "")), int(msg.get("index", 0)), str(msg.get("name", "")))
		"left":
			# The server lost that player's socket. A link that is still up stays: a blip in the player's line to the
			# server is no reason to drop them, and a player who really goes takes the link down with them.
			var id := int(msg["id"])
			if peer and peer.has_peer(id) and bool(peer.get_peer(id).get("connected", false)):
				return
			if peer and peer.has_peer(id):
				peer.remove_peer(id)
			_links.erase(id)
		"closed":
			if not _any_linked():
				_fail("closed")
		"error":
			_fail(str(msg.get("why", "closed")), msg)


## The match's peer, made when the room is open (host) or found (player), and attached to this branch.
func _make_peer() -> void:
	peer = WebRTCMultiplayerPeer.new()
	if peer_id == 1:
		peer.create_server()
	else:
		peer.create_client(peer_id)
	peer.peer_connected.connect(_on_peer_connected)
	if attach:
		multiplayer.multiplayer_peer = peer


## A WebRTC connection to `id`, its offers, answers and candidates going through the room.
func _link(id: int) -> void:
	var conn := WebRTCPeerConnection.new()
	conn.initialize({"iceServers": _ice})
	conn.session_description_created.connect(func(type: String, sdp: String) -> void:
		conn.set_local_description(type, sdp)
		_send({"t": type, "to": id, "sdp": sdp}))
	conn.ice_candidate_created.connect(func(media: String, index: int, name: String) -> void:
		_send({"t": "candidate", "to": id, "media": media, "index": index, "name": name}))
	_links[id] = conn
	peer.add_peer(conn, id)


func _on_peer_connected(id: int) -> void:
	if peer_id != 1:
		_deadline = 0.0
	step.emit("linked", id)
	linked.emit(id)


func _any_linked() -> bool:
	if peer == null:
		return false
	for id: int in peer.get_peers():
		if bool(peer.get_peer(id).get("connected", false)):
			return true
	return false


func _send(msg: Dictionary) -> void:
	if _ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_ws.send_text(JSON.stringify(msg))


func _fail(why: String, detail: Dictionary = {}) -> void:
	_done = true
	_deadline = 0.0
	if _ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_ws.close(1000, why)
	failed.emit(why, detail)
