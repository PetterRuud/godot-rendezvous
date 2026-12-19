class_name SplitPeer
extends MultiplayerPeerExtension

## A MultiplayerPeer around another whose messages have a size limit, which splits the reliable
## messages that are larger into parts and puts them together again at the other end before
## SceneMultiplayer sees them. WebRTC's data channels refuse a message over about 256 KB
## (webrtc-native 1.2.2: "Message size exceeds limit", and the message is lost). ENet splits by
## itself and needs no wrapping.
##
## With Rendezvous, set its `attach` off and attach the peer inside a SplitPeer once it is made: on
## the host's `code_ready`, and on a player's `step` "found".
##
## Each message gets one byte in front: WHOLE, or FIRST, MORE and LAST for its parts. A reliable
## channel keeps the parts in order, and one put sends all of a message's parts at once, so the parts
## of one sender on one channel are never mixed with another message; a send that failed half way
## (its peer going) leaves parts that the next FIRST or WHOLE throws away. What comes in is not
## trusted: a message put together past assembly_max is thrown away, as is anything that is not one
## of the three kinds. SceneMultiplayer then checks the whole message as it would any other.

const WHOLE := 0
const MORE := 1
const LAST := 2
const FIRST := 3
## The largest part: well under the data channel's limit.
const PART := 64 * 1024
## The largest message put together, unless the game gives its own.
const ASSEMBLY_MAX := 16 * 1024 * 1024

var inner: MultiplayerPeer
## The largest message put together: a peer sending more is not trusted.
var assembly_max := ASSEMBLY_MAX
## The messages that have come in whole: [bytes, peer, channel, mode], first in first out.
var _in: Array = []
## "peer:channel" -> the parts of a message so far, or null for one past assembly_max, dropped up to its LAST.
var _parts: Dictionary = {}
var _channel := 0
var _mode := MultiplayerPeer.TRANSFER_MODE_RELIABLE
var _target := 0


func _init(wrapped: MultiplayerPeer, largest := ASSEMBLY_MAX) -> void:
	inner = wrapped
	assembly_max = largest
	inner.peer_connected.connect(func(id: int) -> void: peer_connected.emit(id))
	inner.peer_disconnected.connect(func(id: int) -> void:
		for key in _parts.keys():
			if str(key).get_slice(":", 0) == str(id):
				_parts.erase(key)
		peer_disconnected.emit(id))


## The message split as it goes out: each part with its byte in front.
static func split(data: PackedByteArray, part := PART) -> Array[PackedByteArray]:
	var out: Array[PackedByteArray] = []
	if data.size() <= part:
		var whole := PackedByteArray([WHOLE])
		whole.append_array(data)
		out.append(whole)
		return out
	var at := 0
	while at < data.size():
		var piece := PackedByteArray([LAST if at + part >= data.size() else (FIRST if at == 0 else MORE)])
		piece.append_array(data.slice(at, at + part))
		out.append(piece)
		at += part
	return out


func _poll() -> void:
	inner.poll()
	while inner.get_available_packet_count() > 0:
		var from := inner.get_packet_peer()
		var channel := inner.get_packet_channel()
		var mode := inner.get_packet_mode()
		_take(inner.get_packet(), from, channel, mode)


## A message as it came: whole, or a part of one.
func _take(data: PackedByteArray, from: int, channel: int, mode: int) -> void:
	if data.is_empty():
		return
	var key := "%d:%d" % [from, channel]
	var kind := data[0]
	var body := data.slice(1)
	if kind == WHOLE:
		_parts.erase(key)
		# An empty message would stop SceneMultiplayer's reading for the frame: none is sent.
		if not body.is_empty():
			_in.append([body, from, channel, mode])
	elif kind == FIRST or kind == MORE or kind == LAST:
		if kind == FIRST:
			_parts[key] = PackedByteArray()
		# A part with no FIRST before it is dropped, up to its LAST. A PackedByteArray is a value: the
		# parts are added to this copy, which is put back.
		var dropping: bool = not _parts.has(key) or _parts[key] == null
		var so_far := PackedByteArray() if dropping else (_parts[key] as PackedByteArray)
		if not dropping and so_far.size() + body.size() <= assembly_max:
			so_far.append_array(body)
		else:
			dropping = true
		if kind != LAST:
			_parts[key] = null if dropping else so_far
		else:
			_parts.erase(key)
			if not dropping and not so_far.is_empty():
				_in.append([so_far, from, channel, mode])


func _put_packet_script(buffer: PackedByteArray) -> Error:
	inner.transfer_channel = _channel
	inner.transfer_mode = _mode
	inner.set_target_peer(_target)
	# Unreliable messages go whole, as a part lost would lose them all: keep them small.
	var parts := split(buffer) if _mode == MultiplayerPeer.TRANSFER_MODE_RELIABLE else split(buffer, buffer.size())
	for part in parts:
		var err := inner.put_packet(part)
		if err != OK:
			return err
	return OK


func _get_packet_script() -> PackedByteArray:
	if _in.is_empty():
		return PackedByteArray()
	return (_in.pop_front() as Array)[0]


func _get_available_packet_count() -> int:
	return _in.size()


func _get_packet_peer() -> int:
	return int(_in[0][1]) if not _in.is_empty() else 0


func _get_packet_channel() -> int:
	return int(_in[0][2]) if not _in.is_empty() else 0


func _get_packet_mode() -> MultiplayerPeer.TransferMode:
	return int(_in[0][3]) as MultiplayerPeer.TransferMode if not _in.is_empty() else MultiplayerPeer.TRANSFER_MODE_RELIABLE


func _get_max_packet_size() -> int:
	return assembly_max


func _set_transfer_channel(channel: int) -> void:
	_channel = channel


func _get_transfer_channel() -> int:
	return _channel


func _set_transfer_mode(mode: MultiplayerPeer.TransferMode) -> void:
	_mode = mode


func _get_transfer_mode() -> MultiplayerPeer.TransferMode:
	return _mode


func _set_target_peer(peer: int) -> void:
	_target = peer


func _is_server() -> bool:
	return inner.get_unique_id() == 1


func _get_unique_id() -> int:
	return inner.get_unique_id()


func _get_connection_status() -> MultiplayerPeer.ConnectionStatus:
	return inner.get_connection_status()


func _close() -> void:
	inner.close()
	_in.clear()
	_parts.clear()


func _disconnect_peer(peer: int, force: bool) -> void:
	inner.disconnect_peer(peer, force)


func _set_refuse_new_connections(enable: bool) -> void:
	inner.refuse_new_connections = enable


func _is_refusing_new_connections() -> bool:
	return inner.refuse_new_connections


func _is_server_relay_supported() -> bool:
	return inner.is_server_relay_supported()
