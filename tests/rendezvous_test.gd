## The addon against a running server (RENDEZVOUS_SERVER, default ws://127.0.0.1:8787: `pnpm dev` in worker/). Two
## players in this process, each in a branch with its own SceneMultiplayer, as two games would be: one hosts and gets
## a code, the other joins with it, they link over WebRTC, and an RPC goes from player to host. Then: a code nobody
## hosts, and a player with another version, are turned away with why; the host closing the room keeps the link. Last,
## four players: the host and three others all link, and an RPC between two players goes through the host; a player
## whose line to the server drops stays linked, and the host's room ending under it says `room_ended`. First, without
## the server, SplitPeer's parts are put together and what does not belong is thrown away.
##   godot --headless --path . -s tests/rendezvous_test.gd
extends SceneTree

const TIMEOUT_MSEC := 20000

var failures: Array[String] = []
var server := OS.get_environment("RENDEZVOUS_SERVER") if OS.has_environment("RENDEZVOUS_SERVER") else "ws://127.0.0.1:8787"


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	_split_peer()
	_check(Rendezvous.available(), "this build can make WebRTC links (webrtc-native is there)")
	var cf := [{"urls": ["stun:stun.cloudflare.com:3478"]}, {"urls": ["turn:turn.cloudflare.com:3478?transport=udp",
		"turn:turn.cloudflare.com:3478?transport=tcp", "turns:turn.cloudflare.com:5349?transport=tcp",
		"turn:turn.cloudflare.com:443?transport=udp"], "username": "u", "credential": "c"}, {"urls": ["turns:only.example:443"]}]
	_check(Rendezvous.usable_ice(cf, false) == [{"urls": ["stun:stun.cloudflare.com:3478"]}, {"urls": ["turn:turn.cloudflare.com:3478?transport=udp",
		"turn:turn.cloudflare.com:443?transport=udp"], "username": "u", "credential": "c"}], "desktop builds keep only UDP relays, and drop a server left with none")
	_check(Rendezvous.usable_ice(cf, true) == cf, "browsers keep every relay")
	var a := _branch("A")
	var b := _branch("B")
	var host := _rendezvous(a, "0.2.0")
	var guest := _rendezvous(b, "0.2.0")

	var codes: Array[String] = []
	host.code_ready.connect(func(c: String) -> void: codes.append(c))
	host.host(2)
	await _until(func() -> bool: return not codes.is_empty())
	_check(codes.size() == 1 and codes[0].length() == 6, "the host gets a six-letter code: %s" % [codes])
	_check(a.multiplayer.is_server() and a.multiplayer.get_unique_id() == 1, "the host's branch is the server, peer 1")

	var up := {"a": [], "b": []}
	a.multiplayer.peer_connected.connect(func(id: int) -> void: up["a"].append(id))
	b.multiplayer.connected_to_server.connect(func() -> void: up["b"].append(1))
	var typed := codes[0].to_lower().insert(3, "-") if not codes.is_empty() else ""
	guest.join(typed)
	await _until(func() -> bool: return not up["a"].is_empty() and not up["b"].is_empty())
	_check(up["a"] == [guest.peer_id] and guest.peer_id == 2, "the host sees the player join as peer 2: %s" % [up["a"]])
	_check(up["b"] == [1], "the player connects to the host, by the code typed in lower case with a dash")

	var echo_a: Echo = a.get_node("Echo")
	b.get_node("Echo").rpc_id(1, "said", "hello from B")
	await _until(func() -> bool: return echo_a.heard != "")
	_check(echo_a.heard == "hello from B" and echo_a.from == 2, "an RPC goes from player to host over WebRTC: %s from %d" % [echo_a.heard, echo_a.from])

	var failed := {}
	var closed_ended := [0]
	guest.failed.connect(func(why: String, _d: Dictionary) -> void: failed["guest"] = why)
	host.room_ended.connect(func() -> void: closed_ended[0] += 1)
	host.close()
	await create_timer(1.0).timeout
	_check(not failed.has("guest") and b.multiplayer.multiplayer_peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED,
		"the host closing the room keeps the link")
	_check(closed_ended[0] == 0, "and a room the host closes is not a room that ended")

	var nobody := _rendezvous(_branch("C"), "0.2.0")
	var why_c := []
	nobody.failed.connect(func(why: String, _d: Dictionary) -> void: why_c.append(why))
	nobody.join("ABCDEF")
	await _until(func() -> bool: return not why_c.is_empty())
	_check(why_c == ["no-room"], "a code nobody hosts: no-room (%s)" % [why_c])

	var other_host := _rendezvous(_branch("D"), "0.3.0")
	var other_codes: Array[String] = []
	other_host.code_ready.connect(func(c: String) -> void: other_codes.append(c))
	other_host.host(2)
	await _until(func() -> bool: return not other_codes.is_empty())
	var older := _rendezvous(_branch("E"), "0.2.0")
	var refused := []
	older.failed.connect(func(why: String, d: Dictionary) -> void: refused.append([why, d.get("host_version", "")]))
	older.join(other_codes[0] if not other_codes.is_empty() else "")
	await _until(func() -> bool: return not refused.is_empty())
	_check(refused == [["version", "0.3.0"]], "another version is turned away, with the host's: %s" % [refused])
	other_host.close()

	await _four_players()

	for f in failures:
		printerr(f)
	print("OK" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


## A room for four: the host and three players link (a star: each player to the host, peer 1), and an RPC from one
## player to another goes through the host, as SceneMultiplayer relays between clients by itself.
## A message larger than a WebRTC message goes in parts and comes out whole; a message put together past the cap is
## thrown away, and what follows it still comes through.
func _split_peer() -> void:
	var reliable := MultiplayerPeer.TRANSFER_MODE_RELIABLE
	var peer := SplitPeer.new(OfflineMultiplayerPeer.new(), 1024 * 1024)
	var big := Crypto.new().generate_random_bytes(300 * 1024)
	var parts := SplitPeer.split(big)
	_check(parts.size() == 5 and parts.all(func(p: PackedByteArray) -> bool: return p.size() <= SplitPeer.PART + 1)
		and parts[0][0] == SplitPeer.FIRST and parts[1][0] == SplitPeer.MORE and parts[4][0] == SplitPeer.LAST, "SplitPeer: 300 KB goes in five parts of at most 64 KB")
	for part in parts:
		peer._take(part, 2, 0, reliable)
	peer._take(SplitPeer.split(PackedByteArray([7, 8]))[0], 3, 0, reliable)
	_check(peer._get_available_packet_count() == 2 and peer._get_packet_peer() == 2 and peer._get_packet_script() == big
		and peer._get_packet_peer() == 3 and peer._get_packet_script() == PackedByteArray([7, 8]), "SplitPeer: the parts come out whole, from their sender")
	var chunk := PackedByteArray([SplitPeer.MORE])
	chunk.resize(SplitPeer.PART + 1)
	chunk[0] = SplitPeer.FIRST
	peer._take(chunk, 2, 0, reliable)
	chunk[0] = SplitPeer.MORE
	for i in peer.assembly_max / SplitPeer.PART + 2:
		peer._take(chunk, 2, 0, reliable)
	peer._take(PackedByteArray([SplitPeer.LAST, 1]), 2, 0, reliable)
	peer._take(PackedByteArray([9, 1, 2]), 2, 0, reliable)
	peer._take(SplitPeer.split(PackedByteArray([5]))[0], 2, 0, reliable)
	peer._take(PackedByteArray([SplitPeer.WHOLE]), 2, 0, reliable)
	peer._take(PackedByteArray([SplitPeer.LAST]), 2, 0, reliable)
	_check(peer._get_available_packet_count() == 1 and peer._get_packet_script() == PackedByteArray([5]),
		"SplitPeer: a message past the cap, one of no known kind, and empty ones are thrown away; the next comes through")
	# A message whose parts broke off (a send that failed half way) is not run into the next one.
	var first := SplitPeer.split(Crypto.new().generate_random_bytes(200 * 1024))
	var second := Crypto.new().generate_random_bytes(150 * 1024)
	peer._take(first[0], 4, 0, reliable)
	peer._take(first[1], 4, 0, reliable)
	for part in SplitPeer.split(second):
		peer._take(part, 4, 0, reliable)
	peer._take(first[3], 4, 0, reliable)
	_check(peer._get_available_packet_count() == 1 and peer._get_packet_script() == second,
		"SplitPeer: parts broken off are dropped when the next message begins, and a last part with no first goes too")
	_check(SplitPeer.new(OfflineMultiplayerPeer.new())._get_max_packet_size() == SplitPeer.ASSEMBLY_MAX, "SplitPeer: the cap is 16 MiB unless given")


func _four_players() -> void:
	var h := _rendezvous(_branch("H4"), "0.2.0")
	var four: Array[String] = []
	h.code_ready.connect(func(c: String) -> void: four.append(c))
	h.host(4)
	await _until(func() -> bool: return not four.is_empty())
	var hb: Node = h.get_parent()
	var at_host: Array[int] = []
	hb.multiplayer.peer_connected.connect(func(id: int) -> void: at_host.append(id))
	var players: Array[Rendezvous] = []
	for i in 3:
		var p := _rendezvous(_branch("P%d" % i), "0.2.0")
		p.join(four[0] if not four.is_empty() else "")
		players.append(p)
	await _until(func() -> bool: return at_host.size() == 3 and players.all(func(p: Rendezvous) -> bool:
		return p.get_parent().multiplayer.multiplayer_peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED))
	at_host.sort()
	_check(at_host == [2, 3, 4], "a room for four: the host sees players 2, 3 and 4 join (%s)" % [at_host])
	_check(players.all(func(p: Rendezvous) -> bool: return p.get_parent().multiplayer.multiplayer_peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED),
		"all three players are connected to the host")
	var by_id := {}
	for p in players:
		by_id[p.peer_id] = p.get_parent()
	if by_id.has(2) and by_id.has(3):
		# Players hear of each other from the host (SceneMultiplayer's relay), a moment after each links: wait for it,
		# as a game would before sending to another player.
		await _until(func() -> bool: return by_id[3].multiplayer.get_peers().has(2))
		_check(by_id[3].multiplayer.get_peers().has(2), "player 3 hears of player 2 from the host")
		var heard_at_2: Echo = by_id[2].get_node("Echo")
		by_id[3].get_node("Echo").rpc_id(2, "said", "hello from 3")
		await _until(func() -> bool: return heard_at_2.heard != "")
		_check(heard_at_2.heard == "hello from 3" and heard_at_2.from == 3, "an RPC from player 3 to player 2 goes through the host: %s from %d" % [heard_at_2.heard, heard_at_2.from])
	var fifth := _rendezvous(_branch("P5"), "0.2.0")
	var turned: Array = []
	fifth.failed.connect(func(why: String, _d: Dictionary) -> void: turned.append(why))
	fifth.join(four[0] if not four.is_empty() else "")
	await _until(func() -> bool: return not turned.is_empty())
	_check(turned == ["full"], "a fifth player finds the room full (%s)" % [turned])
	# A player's line to the server drops while their link holds: the host keeps them.
	var gone: Array[int] = []
	hb.multiplayer.peer_disconnected.connect(func(id: int) -> void: gone.append(id))
	players[0]._ws.close(1000, "test")
	await create_timer(2.0).timeout
	_check(gone.is_empty() and hb.multiplayer.get_peers().size() == 3,
		"a player's line to the server drops; the host keeps their link (%s gone)" % [gone])
	# The host's room ends under it (its time up, or its own line to the server gone) with players linked.
	var ended := [0]
	h.room_ended.connect(func() -> void: ended[0] += 1)
	h._ws.close(1000, "test")
	await _until(func() -> bool: return ended[0] > 0)
	_check(ended[0] == 1 and hb.multiplayer.get_peers().size() == 3, "the host's room ends with players linked: room_ended, and the links stay")
	h.close()


## A branch with its own SceneMultiplayer, as a separate game would have, and an Echo node for the RPC.
func _branch(name: String) -> Node:
	var n := Node.new()
	n.name = name
	root.add_child(n)
	set_multiplayer(SceneMultiplayer.new(), n.get_path())
	var echo := Echo.new()
	echo.name = "Echo"
	n.add_child(echo)
	return n


func _rendezvous(branch: Node, version: String) -> Rendezvous:
	var r := Rendezvous.new()
	r.server = server
	r.game = "openfire"
	r.version = version
	branch.add_child(r)
	return r


func _until(done: Callable) -> void:
	var start := Time.get_ticks_msec()
	while not done.call() and Time.get_ticks_msec() - start < TIMEOUT_MSEC:
		await process_frame


func _check(ok: bool, what: String) -> void:
	print("%s  %s" % ["ok  " if ok else "FAIL", what])
	if not ok:
		failures.append(what)


class Echo:
	extends Node

	var heard := ""
	var from := 0

	@rpc("any_peer", "call_remote", "reliable")
	func said(text: String) -> void:
		heard = text
		from = multiplayer.get_remote_sender_id()
