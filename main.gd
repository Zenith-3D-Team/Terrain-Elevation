extends Node
## Terrain Elevation: hills under Factorio's flat world, for Zenith (Factorio in 3D). Drawn
## only: Factorio stays flat and nothing this add-on does changes the game. Zenith lifts what it
## draws by the height under it (add-on API 1.2, api.terrain): the ground, every building, belts
## and the items on them, ghosts, wires, icons and effects, and the mouse and camera follow.
##
## This script gathers what the heights depend on from the client's world, a few chunks a frame
## (each chunk's water, cliffs and buildings, kept once read), and when that or the settings change
## it has scripts/heights.gd work out a new field on a worker thread and hands it to Zenith; a
## field that must move (new ground coming into view) starts at once, ahead of the camera (0.1.6).
##
## Zenith draws a chunk again for many reasons (a building placed or turned next to it, the bridge
## sending it again to heal losses, a model finishing loading) and keeps its records in the order
## they last came, so a chunk read again often lists the same cliffs and buildings in another
## order: taken for a change, that made a whole new field (0.6-0.8 s on a worker) every few seconds
## for as long as Zenith ran. So a chunk counts as changed only when what it holds changed (a
## signature that ignores the order), and only inside the field's square; changes close together
## make one field, the field keeps its place until the focus moves far, and only the stages a
## change touches are worked out again (heights.gd's layers).

const Heights := preload("scripts/heights.gd")

## Main-thread time a frame for reading chunks (µs): reading stops past it (one chunk at least),
## so the add-on never takes much of Zenith's frame from its own work (belts first).
const READ_USEC := 1000
## Chunks read a frame at most (each is a 32 x 32 loop and a walk over its records).
const CHUNKS_PER_FRAME := 6
## Chunks looked at a frame when looking for new ones (a long view distance loads thousands).
const SCAN_PER_FRAME := 1500
## Seconds between looking for chunks that arrived or changed.
const SCAN_EVERY := 0.5
## A new field once the focus is this far (tiles) from the middle of the one shown.
const RECENTRE := 256.0
## Seconds without a change before a new field is worked out (so a burst of chunks makes one).
const SETTLE := 0.8
## While changes keep coming (walking into new ground), a field after this many seconds anyway.
const MAX_WAIT := 8.0
## Seconds at least from one field to the next: building a row of machines makes one or two, not
## one per building.
const MIN_GAP := 3.0
## Chunks kept read at most; past it the farthest of those no longer loaded go first.
const KEEP_CHUNKS := 6000
## The signature of nothing (_sig of an empty list).
const NO_SIG := [0, 0, 0]

## "Hills arrive with the chunks" (the setting `responsive`, on by default; off: as before):
## A field that must move (the focus far from its middle, or about to be: see AHEAD) starts at
## once, not after the chunks' reading settles (while walking into new ground it never settled,
## so a moved field waited MAX_WAIT, 8 s, and the new ground showed flat all that time), as a
## high-priority job, centred ahead of the focus's movement.
## Seconds of the focus's movement the field is placed ahead by, and prefetched for: a field is
## started once the focus will be RECENTRE from the middle that soon.
const LEAD := 2.5
## Tiles at most the field's middle is put ahead of the focus.
const AHEAD_MAX := 192.0
## A jump further than this (tiles) in a frame is a teleport or a remote view, not movement.
const JUMP := 96.0
## The first field (none shown) waits for the chunks this many rings round the focus to be read
## (their water, cliffs and buildings, so the near ground doesn't change again a moment later),
## FIRST_WAIT seconds at most.
const NEAR_RINGS := 6
const FIRST_WAIT := 1.0
## Reading while chunks that near are unread: more chunks and main-thread time a frame.
const READ_USEC_NEAR := 3000
const CHUNKS_PER_FRAME_NEAR := 24
## Changes inside the field (chunks read, buildings placed) wait less.
const SETTLE_QUICK := 0.4
const MAX_WAIT_QUICK := 2.0
const MIN_GAP_QUICK := 1.5
## "Calm redraws" (the setting `batch_changes`, on by default; off: as before 0.1.9): a change that
## needs the whole field worked out again (cliffs, water, buildings far apart; half a second to
## seconds on a worker, and Zenith taking the new field in) waits for a longer quiet moment, and not
## while the focus moves (walking into new ground reads cliffs a few chunks at a time: each made a
## new field). A move still starts at once.
const SETTLE_CALM := 2.5
const MAX_WAIT_CALM := 15.0
const MIN_GAP_CALM := 8.0
## Tiles a second above which the focus counts as moving.
const MOVING := 4.0
## Tiles round a chunk whose buildings changed that a patch redoes past its largest building
## ("Quick building updates": heights.gd's patch_rects).
const PATCH_PAD := 8.0

var api

var _values := {}
## Zenith's TerrainFieldNative (api.terrain.native(): its C++ for heights.gd's maths), or null on a
## Zenith or platform without it ("Fast native maths").
var _native = null
var _planet := ""
var _seed := 0

var _read := {}  # Vector2i -> true: chunks whose water, cliffs and buildings were read
var _wet := {}  # Vector2i -> PackedByteArray: chunks with water or void
var _cliffs := {}  # Vector2i -> [[Vector2 position, Vector2 high side, String orientation], ...]
var _pads := {}  # Vector2i -> [[Vector2 position, Vector2 half size], ...]: buildings levelled under
var _wet_sigs := {}  # Vector2i -> signature (_sig) of the same, kept beside each
var _cliff_sigs := {}
var _pad_sigs := {}
var _queue: Array = []  # chunks to read, from _queue_at on
var _queue_at := 0
var _queued := {}  # the same, to look up
var _scan := 0.0
var _scan_list: Array = []  # the chunks loaded when the scan began, looked at from _scan_at on
var _scan_at := 0
var _scan_rings := {}  # ring round the focus -> chunks found by the scan to read
var _loaded := {}  # Vector2i -> true: the chunks the last full scan found loaded

var _dirty := true
var _quiet := 0.0  # seconds since the last change
var _waited := 0.0  # seconds since the field first needed redrawing
var _since := MIN_GAP  # seconds since the last field was started
var _centre := Vector2.INF  # the middle of the field shown
var _origin := Vector2.ZERO  # and its first texel's corner
var _layers: Heights.Layers  # the last field's stages, for the next (heights.gd)
var _job: Heights
var _task := -1
var _last_focus := Vector2.INF  # the focus a frame ago
var _vel := Vector2.ZERO  # its movement, tiles a second, smoothed
var _scanned := false  # a scan of the loaded chunks has ended since the game (or planet) began
var _full := true  # a change since the last field needs it all worked out again
var _pad_rects: Array = []  # world Rect2s where only buildings changed since the last field


func addon_start(a) -> void:
	api = a
	if api.get("terrain") == null or api.get("settings") == null:
		api.note("needs Zenith's add-on API 1.2 (api.terrain): update Zenith")
		set_process(false)
		return
	var s = api.settings
	_values["enabled"] = s.add("enabled", "bool", true, "Hills", {"section": "Terrain",
		"note": "Draws hills under the factory. Factorio itself stays flat."})
	_values["height"] = s.add("height", "number", 6.0, "Hill height", {"min": 0.0, "max": 16.0, "step": 0.5, "unit": "tiles",
		"section": "Terrain", "note": "The highest the hills rise. Keep it low for belts and rails to look right on slopes."})
	_values["hill_size"] = s.add("hill_size", "number", 192.0, "Hill size", {"min": 48.0, "max": 480.0, "step": 8.0, "unit": "tiles",
		"section": "Terrain", "note": "How wide a hill is. Wider hills are gentler slopes."})
	_values["detail"] = s.add("detail", "number", 1.0, "Small bumps", {"min": 0.0, "max": 1.0, "step": 0.05,
		"section": "Terrain", "note": "Little rises and dips on top of the hills."})
	_values["shore"] = s.add("shore", "number", 28.0, "Flat ground by water", {"min": 0.0, "max": 96.0, "step": 4.0, "unit": "tiles",
		"section": "Terrain", "note": "How far from lakes and the sea the ground slopes down to the water's level."})
	_values["cliff_height"] = s.add("cliff_height", "number", 2.2, "Cliff height", {"min": 0.0, "max": 8.0, "step": 0.5, "unit": "tiles",
		"section": "Cliffs", "note": "How much higher the ground is on a cliff's high side. 0: cliffs on the hills as they are."})
	_values["cliff_seat"] = s.add("cliff_seat", "bool", true, "Step on the cliff's line", {"section": "Cliffs",
		"note": "The ground steps up right at the cliff's line, so the rock's whole face shows. Off: the step under the rock's front, as before 0.1.7 (a south-facing cliff's face half buried)."})
	_values["cliff_trace"] = s.add("cliff_trace", "bool", true, "Step follows the rock", {"section": "Cliffs",
		"note": "The step follows each cliff's own rock, round its corners and to a chain's end, and only the cliff beside it decides which side the ground is on. Off: as 0.1.7 (a groove a tile or two in front of the rock, where the cliffs round it lifted the ground; corners' steps off their rock)."})
	_values["cliff_ground"] = s.add("cliff_ground", "bool", true, "Bare ground by cliffs", {"section": "Cliffs",
		"note": "The ground at a cliff's foot and along its top drawn as bare rock and dirt, as Factorio's cliffs' scree. Needs a Zenith that reads it (0.2.3); its own switch: --cliff-ground-tint=off."})
	_values["responsive"] = s.add("responsive", "bool", true, "Hills arrive with the chunks", {"section": "Terrain",
		"note": "Works out the hills at once when the view moves to new ground, ahead of the way it moves. Off: as before, once the chunks' reading settles (up to 8 s while moving)."})
	_values["fade_in"] = s.add("fade_in", "number", 0.6, "Fade new hills in", {"min": 0.0, "max": 2.0, "step": 0.1, "unit": "s",
		"section": "Terrain", "note": "New hills rise over this time instead of popping up. 0: at once, as before."})
	_values["level_buildings"] = s.add("level_buildings", "bool", true, "Level the ground under buildings", {"section": "Terrain",
		"note": "Flattens the hills under every building, belts, rails and pipes included, blending back into them around it."})
	_values["patch_buildings"] = s.add("patch_buildings", "bool", true, "Quick building updates", {"section": "Terrain",
		"note": "A building placed or removed redoes only the ground round it, and nothing is sent when no height changed. Off: the whole field again, faded in, as before 0.1.9."})
	_values["batch_changes"] = s.add("batch_changes", "bool", true, "Calm redraws", {"section": "Terrain",
		"note": "Cliffs and water found while exploring are gathered into one new field when you stop, not one every few seconds. Off: as before 0.1.9."})
	_values["fast_native"] = s.add("fast_native", "bool", true, "Fast native maths", {"section": "Terrain",
		"note": "Works the hills out in Zenith's C++ (the same heights, several times faster). Off, or on a Zenith without it: in this add-on's own script, as before 0.1.11."})
	_native = api.terrain.native() if api.terrain.has_method("native") else null
	s.changed.connect(_on_setting)
	api.game_started.connect(_reset)
	api.game_ended.connect(_reset)


func addon_stop() -> void:
	_wait_job()
	if api != null and api.get("terrain") != null:
		api.terrain.clear()


func _on_setting(id: String, value) -> void:
	_values[id] = value
	if id == "enabled":
		if not bool(value):
			api.terrain.clear()
			_centre = Vector2.INF
	_changed()


func _reset() -> void:
	_forget_all()
	_planet = ""


## Everything read and worked out goes (a new game, another planet).
func _forget_all() -> void:
	_wait_job()
	_read.clear()
	_wet.clear()
	_cliffs.clear()
	_pads.clear()
	_wet_sigs.clear()
	_cliff_sigs.clear()
	_pad_sigs.clear()
	_queue.clear()
	_queue_at = 0
	_queued.clear()
	_scan_list = []
	_scan_at = 0
	_scan_rings.clear()
	_loaded.clear()
	_layers = null
	_centre = Vector2.INF
	_since = MIN_GAP
	_last_focus = Vector2.INF
	_vel = Vector2.ZERO
	_scanned = false
	_pad_rects.clear()
	_changed()


## Something the hills depend on changed: in chunk `c` (only counted inside the field's square,
## where it shows), or a setting (no chunk). `pads`: only the chunk's buildings changed, the ground
## inside that world Rect2 is all they touch.
func _changed(c = null, pads = null) -> void:
	if c != null and _centre != Vector2.INF and not _area(_origin).has_point(Vector2(c) * 32.0):
		return  # outside the field: read in by the field that reaches it
	if pads is Rect2:
		_pad_rects.append(pads)
	else:
		_full = true
	if not _dirty:
		_waited = 0.0
	_dirty = true
	_quiet = 0.0


func _process(delta: float) -> void:
	_finish_job()
	if not api.in_game() or not bool(_values.get("enabled", true)) or api.world.on_platform():
		if api.terrain.is_on():
			api.terrain.clear()
			_centre = Vector2.INF
		return
	var planet := str(api.world.planet())
	if planet != _planet:
		# Another planet: its own ground, its own hills.
		_forget_all()
		_planet = planet
		_seed = hash(str(api.storage.save_key()) + "/" + planet) & 0x7fffffff
	_scan -= delta
	if _scan <= 0.0 and _scan_at >= _scan_list.size():
		_scan = SCAN_EVERY
		_begin_scan()
	_scan_some()
	_read_some()
	_quiet += delta
	_since += delta
	var focus: Vector2 = api.world.focus()
	var quick := bool(_values.get("responsive", true))
	_track(focus, delta)
	var ahead := _ahead(focus) if quick else focus
	var due := _move_due(focus, ahead)
	if due:
		if not _dirty:
			_waited = 0.0
		_dirty = true
	if _dirty:
		_waited += delta
	if not _dirty or _job != null:
		return
	if quick and due:
		# The field must move: at once (the first one once the near chunks are read).
		if _centre == Vector2.INF and _near_unread(_focus_chunk()) and _waited < FIRST_WAIT:
			return
		_start_job(focus, ahead, true)
		return
	# The chunks found are read first (they would change it again at once), then a quiet moment,
	# and not sooner than MIN_GAP after the last; MAX_WAIT while the changes keep coming.
	var settle := SETTLE_QUICK if quick else SETTLE
	var max_wait := MAX_WAIT_QUICK if quick else MAX_WAIT
	var min_gap := MIN_GAP_QUICK if quick else MIN_GAP
	if not due and not _patch_only() and bool(_values.get("batch_changes", true)) and _centre != Vector2.INF:
		# A whole new field for cliffs, water or many buildings: once things are calm.
		if _vel.length() > MOVING and _waited < MAX_WAIT_CALM:
			return
		settle = SETTLE_CALM
		max_wait = MAX_WAIT_CALM
		min_gap = MIN_GAP_CALM
	var settled := _queue_at >= _queue.size() and _quiet >= settle
	if (settled or _waited >= max_wait) and (_since >= min_gap or _centre == Vector2.INF):
		_start_job(focus, ahead, false)


## Whether only buildings changed since the last field, and a patch may redo just round them.
func _patch_only() -> bool:
	return (not _full and not _pad_rects.is_empty() and bool(_values.get("patch_buildings", true))
		and bool(_values.get("level_buildings", true)))


## The focus's movement, smoothed over about a third of a second (a jump resets it).
func _track(focus: Vector2, delta: float) -> void:
	if _last_focus == Vector2.INF or delta <= 0.0 or focus.distance_to(_last_focus) > JUMP:
		_vel = Vector2.ZERO
	else:
		_vel = _vel.lerp((focus - _last_focus) / delta, 1.0 - exp(-delta * 3.0))
	_last_focus = focus


## Where the focus will be LEAD seconds on (AHEAD_MAX tiles at most).
func _ahead(focus: Vector2) -> Vector2:
	return focus + (_vel * LEAD).limit_length(AHEAD_MAX)


## Whether the field must move: none yet, the focus far from its middle, or (`ahead`) soon to be.
func _move_due(focus: Vector2, ahead: Vector2) -> bool:
	if _centre == Vector2.INF:
		return true
	return focus.distance_to(_centre) > RECENTRE or ahead.distance_to(_centre) > RECENTRE


## Whether chunks within NEAR_RINGS of `focus` are still to be read (or no scan has ended yet).
func _near_unread(focus: Vector2i) -> bool:
	if not _scanned:
		return true
	if _queue_at >= _queue.size():
		return false
	var c: Vector2i = _queue[_queue_at]  # the queue is nearest first
	return maxi(absi(c.x - focus.x), absi(c.y - focus.y)) <= NEAR_RINGS


## A scan starts: the chunks loaded now, looked at a slice a frame (_scan_some), and the chunks
## Zenith drew again since the last scan, read again.
func _begin_scan() -> void:
	_scan_list = api.world.chunks()
	_scan_at = 0
	_scan_rings.clear()
	if not api.terrain.has_method("take_changed_chunks"):
		return
	var focus := _focus_chunk()
	for c in api.terrain.take_changed_chunks():
		if _read.has(c) and not _queued.has(c):
			_read.erase(c)
			_ring_add(c, focus)


func _focus_chunk() -> Vector2i:
	var f: Vector2 = api.world.focus()
	return Vector2i(floori(f.x / 32.0), floori(f.y / 32.0))


## A chunk to read, in its ring round the focus (nearest read first).
func _ring_add(c: Vector2i, focus: Vector2i) -> void:
	_queued[c] = true
	var ring := maxi(absi(c.x - focus.x), absi(c.y - focus.y))
	var list: Array = _scan_rings.get(ring, [])
	if list.is_empty():
		_scan_rings[ring] = list
	list.append(c)


## Looks at SCAN_PER_FRAME of the scan's chunks for ones not read yet; at the scan's end they go
## into the queue, nearest first, and if too many are kept those no longer loaded go.
func _scan_some() -> void:
	if _scan_at >= _scan_list.size() and _scan_rings.is_empty():
		return
	var focus := _focus_chunk()
	var end := mini(_scan_at + SCAN_PER_FRAME, _scan_list.size())
	for i in range(_scan_at, end):
		var c: Vector2i = _scan_list[i]
		if not _read.has(c) and not _queued.has(c):
			_ring_add(c, focus)
	_scan_at = end
	if _scan_at < _scan_list.size():
		return
	if _queue_at > 0:
		_queue = _queue.slice(_queue_at)
		_queue_at = 0
	var rings: Array = _scan_rings.keys()
	rings.sort()
	for ring in rings:
		_queue.append_array(_scan_rings[ring])
	_scan_rings.clear()
	_loaded.clear()
	for c in _scan_list:
		_loaded[c] = true
	_scan_list = []
	_scan_at = 0
	_scanned = true
	if _read.size() > KEEP_CHUNKS:
		_drop_far(focus)


## Too many chunks kept: the farthest of those no longer loaded go (a loaded one would only be read
## again at once).
func _drop_far(focus: Vector2i) -> void:
	var gone: Array = []
	for c in _read:
		if not _loaded.has(c):
			gone.append(c)
	var f := Vector2(focus)
	gone.sort_custom(func(a, b): return Vector2(a).distance_squared_to(f) > Vector2(b).distance_squared_to(f))
	for i in mini(_read.size() - KEEP_CHUNKS, gone.size()):
		var c: Vector2i = gone[i]
		_read.erase(c)
		if _wet.has(c) or _cliffs.has(c) or _pads.has(c):
			_changed(c)
		for d in [_wet, _cliffs, _pads, _wet_sigs, _cliff_sigs, _pad_sigs]:
			d.erase(c)


## Queued chunks read, nearest first, while the frame's READ_USEC lasts: their water (kept only if
## they have any), their cliffs and their buildings. A chunk with none changes nothing (unread
## chunks count as dry land with no cliffs or buildings).
func _read_some() -> void:
	var t0 := Time.get_ticks_usec()
	var n := 0
	var most := CHUNKS_PER_FRAME
	var usec := READ_USEC
	if bool(_values.get("responsive", true)) and _near_unread(_focus_chunk()):
		most = CHUNKS_PER_FRAME_NEAR
		usec = READ_USEC_NEAR
	while n < most and _queue_at < _queue.size():
		if n > 0 and Time.get_ticks_usec() - t0 > usec:
			break
		var c: Vector2i = _queue[_queue_at]
		_queue_at += 1
		_queued.erase(c)
		n += 1
		var kinds: PackedByteArray = api.terrain.chunk_kinds(c)
		if kinds.is_empty():
			continue  # not loaded (yet): looked for again by the next scan
		_read[c] = true
		if kinds.has(1) or kinds.has(2):
			var h := hash([c, kinds])
			_keep(_wet, _wet_sigs, c, kinds, [1, h, h])
		else:
			_keep(_wet, _wet_sigs, c, PackedByteArray(), NO_SIG)
		var found: Array = []
		for cl in api.terrain.cliffs_in_chunk(c):
			var up := _high_side(str(cl["orientation"]))
			if up != Vector2.ZERO:
				found.append([cl["position"], up, str(cl["orientation"])])
		_keep(_cliffs, _cliff_sigs, c, found, _sig(found))
		if api.terrain.has_method("buildings_in_chunk"):
			var pads: Array = api.terrain.buildings_in_chunk(c)
			_keep(_pads, _pad_sigs, c, pads, _sig(pads), true)
	if _queue_at >= _queue.size():
		_queue.clear()
		_queue_at = 0


## What a chunk holds of one kind, kept when it changed: a change is a different signature (the
## same items in another order are no change, and keep the order first read, so the field made
## from them stays the same to the last bit).
func _keep(lists: Dictionary, sigs: Dictionary, c: Vector2i, value, sig: Array, pads := false) -> void:
	if sig == sigs.get(c, NO_SIG):
		return
	var rect = null
	if pads:
		# The ground the chunk's buildings, before and after, can reach.
		var most := 0.0
		for list in [lists.get(c, []), value]:
			for p in list:
				var half: Vector2 = p[1]
				most = maxf(most, maxf(half.x, half.y))
		rect = Rect2(Vector2(c) * 32.0, Vector2(32.0, 32.0)).grow(most + PATCH_PAD)
	if sig == NO_SIG:
		lists.erase(c)
		sigs.erase(c)
	else:
		lists[c] = value
		sigs[c] = sig
	_changed(c, rect)


## A list's signature, whatever its order: its length, the sum and the xor of its items' hashes.
static func _sig(list: Array) -> Array:
	var sum := 0
	var mix := 0
	for item in list:
		var h := hash(item)
		sum += h
		mix ^= h
	return [list.size(), sum, mix]


## Signatures of several chunks together, again whatever their order.
static func _add_sig(to: Array, sig: Array) -> void:
	to[0] += int(sig[0])
	to[1] += int(sig[1])
	to[2] = int(to[2]) ^ int(sig[2])


## Which way the high ground is from a cliff, from Factorio's orientation: the cliff runs from
## the middle of one edge of its cell to the middle of another (or its middle, for "none"), the
## high ground on its left.
static func _high_side(orientation: String) -> Vector2:
	var parts := orientation.split("-to-")
	if parts.size() != 2:
		return Vector2.ZERO
	var run := _edge(parts[1]) - _edge(parts[0])
	if run == Vector2.ZERO:
		return Vector2.ZERO
	run = run.normalized()
	# x east, z (here y) south: the left of a heading (x, z) is (z, -x).
	return Vector2(run.y, -run.x)


static func _edge(name: String) -> Vector2:
	match name:
		"west": return Vector2(-2.0, 0.0)
		"east": return Vector2(2.0, 0.0)
		"north": return Vector2(0.0, -2.0)
		"south": return Vector2(0.0, 2.0)
	return Vector2.ZERO


## The chunks a field with its first corner at `origin` reads from (their north-west corners).
static func _area(origin: Vector2) -> Rect2:
	var span := Heights.SIZE * Heights.STEP
	return Rect2(origin - Vector2(64.0, 64.0), Vector2(span + 128.0, span + 128.0))


## `ahead`: where the focus is heading (the focus itself unless `responsive`); `urgent`: the field
## must move, so the job goes ahead of the pool's long low-priority ones.
func _start_job(focus: Vector2, ahead: Vector2, urgent: bool) -> void:
	var span := Heights.SIZE * Heights.STEP
	var j := Heights.new()
	# The field keeps its place while the focus stays near its middle (a change to the ground then
	# redoes only what it touches); else its corner on a 64-tile step round where the focus is
	# heading, so the hills under a spot stay put as the grid moves (and, the step whole texels,
	# the hills' noise where the squares overlap is copied, not worked out again).
	if not _move_due(focus, ahead):
		j.origin = _origin
	else:
		j.origin = ((ahead - Vector2(span, span) * 0.5) / 64.0).floor() * 64.0
	j.noise_seed = _seed
	j.height = float(_values.get("height", 6.0))
	j.hill_size = float(_values.get("hill_size", 192.0))
	j.detail = float(_values.get("detail", 1.0))
	j.shore = float(_values.get("shore", 28.0))
	j.cliff_height = float(_values.get("cliff_height", 2.2))
	j.seat = bool(_values.get("cliff_seat", true))
	j.trace = bool(_values.get("cliff_trace", true))
	j.near_cliffs = bool(_values.get("cliff_ground", true))
	# Three channels only for a Zenith that reads them: an older one turned the image into one channel.
	j.channels = int(api.terrain.channels()) if api.terrain.has_method("channels") else 2
	j.native = _native if bool(_values.get("fast_native", true)) else null
	j.layers = _layers
	_layers = null  # the job's while it runs
	if j.origin == _origin and _patch_only():
		j.patch_rects = _pad_rects.duplicate()
	_full = false
	_pad_rects.clear()
	# Shallow copies (a base's tens of thousands of buildings are gathered on the worker, not here):
	# a chunk's list is only ever replaced here, never changed in place.
	var inputs := [_wet.duplicate(), _wet_sigs.duplicate(), _cliffs.duplicate(), _cliff_sigs.duplicate(),
		_pads.duplicate() if bool(_values.get("level_buildings", true)) else {}]
	_job = j
	_origin = j.origin
	_centre = j.origin + Vector2(span, span) * 0.5
	_dirty = false
	_waited = 0.0
	_since = 0.0
	_task = WorkerThreadPool.add_task(_gather_and_run.bind(j, inputs), urgent, "Terrain Elevation heights")


## On the worker: the field's inputs from the chunks in its square (and what its cliffs and water
## are, for heights.gd's layers), then the field.
static func _gather_and_run(j: Heights, inputs: Array) -> void:
	var area := _area(j.origin)
	var wet: Dictionary = inputs[0]
	var wet_sigs: Dictionary = inputs[1]
	var cliffs: Dictionary = inputs[2]
	var cliff_sigs: Dictionary = inputs[3]
	var pads: Dictionary = inputs[4]
	var wet_sig := [0, 0, 0]
	for c in wet:
		if area.has_point(Vector2(c) * 32.0):
			j.wet_chunks[c] = wet[c]
			_add_sig(wet_sig, wet_sigs[c])
	var cliff_sig := [0, 0, 0]
	for c in cliffs:
		if area.has_point(Vector2(c) * 32.0):
			j.cliffs.append_array(cliffs[c])
			_add_sig(cliff_sig, cliff_sigs[c])
	j.wet_sig = PackedInt64Array(wet_sig)
	j.cliffs_sig = PackedInt64Array(cliff_sig)
	for c in pads:
		if area.has_point(Vector2(c) * 32.0):
			j.pads.append_array(pads[c])
	j.run()


func _finish_job() -> void:
	if _job == null or not WorkerThreadPool.is_task_completed(_task):
		return
	WorkerThreadPool.wait_for_task_completion(_task)
	var j := _job
	_job = null
	_task = -1
	_layers = j.layers
	if j.unchanged:
		return  # buildings changed, no height did: nothing to send
	if j.image != null and api.in_game() and bool(_values.get("enabled", true)) and not api.world.on_platform():
		# Zenith 0.2.x reads the field's range from here instead of measuring every texel again.
		j.image.set_meta(&"lift_range", j.lift)
		# And (a newer one still) fades it in over the last, so new hills rise instead of popping up.
		var fade := float(_values.get("fade_in", 0.6))
		if fade > 0.0 and j.patched == 0:  # a patch is a few small spots: no fade (one upload, not two)
			j.image.set_meta(&"fade_in", fade)
		api.terrain.set_heights(j.image, j.origin, Heights.STEP)
		api.note("hills drawn round %s: %d cliffs, %d chunks with water, %d buildings; %s worked out, %d ms" % [
			str(_centre), j.cliffs.size(), j.wet_chunks.size(), j.pads.size(),
			", ".join(j.redone) if not j.redone.is_empty() else "nothing", j.millis])


func _wait_job() -> void:
	if _job != null:
		WorkerThreadPool.wait_for_task_completion(_task)
		_layers = _job.layers
		_job = null
		_task = -1
