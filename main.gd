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
const FieldCache := preload("scripts/field_cache.gd")
const Jobs := preload("scripts/jobs.gd")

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
## "Keep places in memory" (the setting `memory_cache`, 0.1.10): the stages (heights.gd's Layers, about
## 14 MB) of this many places the field was at before kept, so going back works out only what changed.
const KEEP_PLACES := 3
## "Keep hills on disk" (the setting `disk_cache`, 0.1.10; scripts/field_cache.gd): the field shown is
## written at most this often (seconds) while it changes, and always when the field moves away, the
## game ends or the add-on stops.
const SAVE_EVERY := 60.0
## A place's first field is written this soon (seconds) once shown.
const SAVE_FIRST := 5.0
## At a start, the first field waits this long at most for the kept one to be read (it shows at once).
const CACHE_WAIT := 2.0
## "Terraces with their cliffs" (the setting `quick_terraces`, 0.1.13): cliffs or water changed in chunks
## this close together (their bounding square, in chunks) make a cheap field (heights.gd's window, with
## "Redo only round changes"), drawn after the quick waits, even while moving, instead of the calm ones.
const QUICK_CHUNKS := 12
## "Fewer kept places on disk" (the setting `disk_overlap`, 0.1.13): a place isn't written when one written
## this session covers this much of it or more (neighbours 64 tiles apart overlap ~96%).
const OVERLAP_SKIP := 0.75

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
var _task: Array = []  # its handle (scripts/jobs.gd)
var _last_focus := Vector2.INF  # the focus a frame ago
var _vel := Vector2.ZERO  # its movement, tiles a second, smoothed
var _scanned := false  # a scan of the loaded chunks has ended since the game (or planet) began
var _full := true  # a change since the last field needs it all worked out again
var _pad_rects: Array = []  # world Rect2s where only buildings changed since the last field
var _kept := {}  # Vector2 field corner -> Heights.Layers (copies without output): "Keep places in memory"
var _kept_order: Array = []  # their corners, oldest first
var _shown_key: Array = []  # what the field Zenith shows was made from (heights.gd's field_key)
var _provisional := false  # the field shown is a kept one or the hills alone: redone once the near chunks are read
var _unsaved := false  # the field shown changed since it was last written to disk
var _save_since := 0.0  # seconds since it was
var _saved_here := false  # a field at this place was written (then only every SAVE_EVERY)
var _saves: Array = []  # fields waiting to be written: [path, settings, origin, channels, field_key, Layers]
var _save_task: Array = []
var _load_task: Array = []  # the kept field near the focus being read at a start
var _load_out := {}
var _load_wait := 0.0
var _noted := false  # a field's line was written this game (_field_note)
var _redo_chunks := {}  # Vector2i -> true: chunks whose cliffs or water changed since the last field
var _wide := false  # and something else did (a setting, chunks dropped): a whole field
var _pad_packs := {}  # Vector2i -> PackedVector2Array: each chunk's buildings, "Buildings kept per chunk"
var _written := {}  # map folder -> [field corners written this session], "Fewer kept places on disk"
## Step timers (`--te-timers` after Zenith's `--`): a frame whose add-on work passes TIMER_MS prints
## each step's milliseconds, so a slow frame says which step it was.
var _timers := OS.get_cmdline_user_args().has("--te-timers") or OS.get_environment("TE_TIMERS") == "1"
var _tm: Array = []
var _tm_at := 0
const TIMER_MS := 8.0


func _mark(step: String) -> void:
	if not _timers:
		return
	var now := Time.get_ticks_usec()
	_tm.append([step, (now - _tm_at) / 1000.0])
	_tm_at = now


func _marks_begin() -> void:
	if _timers:
		_tm.clear()
		_tm_at = Time.get_ticks_usec()


func _marks_end(t0: int) -> void:
	if not _timers:
		return
	var ms := (Time.get_ticks_usec() - t0) / 1000.0
	if ms < TIMER_MS:
		return
	var parts := PackedStringArray()
	for m in _tm:
		if float(m[1]) >= 0.5:
			parts.append("%s %.1f" % [m[0], m[1]])
	print("[te-timers] %.1f ms: %s (read %d, queue %d, scan %d)" % [ms, ", ".join(parts), _read.size(), _queue.size() - _queue_at, _scan_list.size()])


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
	_values["disk_cache"] = s.add("disk_cache", "bool", true, "Keep hills on disk", {"section": "Speed",
		"note": "Finished hills are kept in Zenith's user data (addons-data/terrain-elevation/fields), so a start or a return to a place shows them at once, and only what changed there is worked out again. Off: as before 0.1.10."})
	_values["disk_cache_mb"] = s.add("disk_cache_mb", "number", 512.0, "Disk space for hills", {"min": 64.0, "max": 4096.0, "step": 64.0, "unit": "MB",
		"section": "Speed", "note": "The most the kept hills take on disk (about 10-20 MB a place); the oldest go first."})
	_values["memory_cache"] = s.add("memory_cache", "bool", true, "Keep places in memory", {"section": "Speed",
		"note": "The last few places' hills, cliffs and water kept in memory (about 14 MB each), so going back works out only what changed. Off: as before 0.1.10."})
	_values["quick_start"] = s.add("quick_start", "bool", true, "Hills at once on start", {"section": "Speed",
		"note": "With no hills kept for the place, the hills alone are drawn as soon as the game starts, and cliffs, water and buildings follow once the ground near you is read. Off: as before 0.1.10 (the first hills wait up to a second for it)."})
	_values["fast_native"] = s.add("fast_native", "bool", true, "Fast native maths", {"section": "Terrain",
		"note": "Works the hills out in Zenith's C++ (the same heights, several times faster). Off, or on a Zenith without it: in this add-on's own script, as before 0.1.11."})
	_values["field_notes"] = s.add("field_notes", "bool", false, "Note each field in the log", {"section": "Speed",
		"note": "A line in Zenith's log for every new field (where, its cliffs, water and buildings, how long it took). Off: only the first, as Zenith's log can be slow to write (a log on a hard disk froze the picture for a tenth of a second to a second each time). On: as before 0.1.12."})
	_values["zenith_jobs"] = s.add("zenith_jobs", "bool", true, "Work on Zenith's job threads", {"section": "Speed",
		"note": "Works the hills out and keeps them on Zenith's own job threads, which never hold up drawing (a Zenith with add-on API 1.96). Off, or on an older Zenith: Godot's shared threads, as before 0.1.13."})
	_values["window_redo"] = s.add("window_redo", "bool", true, "Redo only round changes", {"section": "Speed",
		"note": "Cliffs or water found in a few chunks work out only the ground round those chunks again (the same heights). Off: the whole field's cliffs and water, as before 0.1.13."})
	_values["quick_terraces"] = s.add("quick_terraces", "bool", true, "Terraces with their cliffs", {"section": "Terrain",
		"note": "With 'Redo only round changes', cliffs and water found close together are drawn within about 2 s, even while moving. Off: once things are calm (up to 15 s), as before 0.1.13."})
	_values["pad_cache"] = s.add("pad_cache", "bool", true, "Buildings kept per chunk", {"section": "Speed",
		"note": "Each chunk's buildings kept in a compact list, so a new field gathers them quickly. Off: as before 0.1.13."})
	_values["disk_overlap"] = s.add("disk_overlap", "bool", true, "Fewer kept places on disk", {"section": "Speed",
		"note": "A place isn't written to disk when one written this session covers three quarters of it or more. Off: every place written, as before 0.1.13."})
	_native = api.terrain.native() if api.terrain.has_method("native") else null
	s.changed.connect(_on_setting)
	api.game_started.connect(_reset)
	api.game_ended.connect(_reset)


func addon_stop() -> void:
	_wait_job()
	_wait_load()
	_save_field()
	_flush_saves()
	if api != null and api.get("terrain") != null:
		api.terrain.clear()


## Zenith quitting doesn't stop its add-ons first: the field shown written as the node leaves.
func _notification(what: int) -> void:
	if (what == NOTIFICATION_WM_CLOSE_REQUEST or what == NOTIFICATION_EXIT_TREE) and api != null:
		_wait_job()
		_save_field()
		_flush_saves()


func _on_setting(id: String, value) -> void:
	_values[id] = value
	if id == "enabled":
		if not bool(value):
			api.terrain.clear()
			_centre = Vector2.INF
			_shown_key = []
	if id == "memory_cache" and not bool(value):
		_kept.clear()
		_kept_order.clear()
	if id == "pad_cache" and not bool(value):
		_pad_packs.clear()
	if id.begins_with("disk_cache") or id in ["memory_cache", "quick_start", "field_notes", "zenith_jobs", "window_redo",
			"quick_terraces", "pad_cache", "disk_overlap"]:
		return  # how fields are kept, not what they are
	_changed()


func _reset() -> void:
	_forget_all()
	_planet = ""


## Everything read and worked out goes (a new game, another planet); the field shown is written to
## disk first ("Keep hills on disk").
func _forget_all() -> void:
	_wait_job()
	_wait_load()
	_save_field()
	_kept.clear()
	_kept_order.clear()
	_shown_key = []
	_noted = false
	_provisional = false
	_unsaved = false
	_saved_here = false
	_read.clear()
	_wet.clear()
	_cliffs.clear()
	_pads.clear()
	_pad_packs.clear()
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
		if c != null:
			_redo_chunks[c] = true
		else:
			_wide = true
	if not _dirty:
		_waited = 0.0
	_dirty = true
	_quiet = 0.0


func _process(delta: float) -> void:
	var t0 := Time.get_ticks_usec()
	_marks_begin()
	_process_steps(delta)
	_marks_end(t0)


func _process_steps(delta: float) -> void:
	_finish_job()
	_mark("finish_job")
	_save_some(delta)
	_mark("save_some")
	if not api.in_game() or not bool(_values.get("enabled", true)) or api.world.on_platform():
		if api.terrain.is_on():
			api.terrain.clear()
			_centre = Vector2.INF
			_shown_key = []
		return
	var planet := str(api.world.planet())
	if planet != _planet:
		# Another planet: its own ground, its own hills.
		_forget_all()
		_planet = planet
		_seed = hash(str(api.storage.save_key()) + "/" + planet) & 0x7fffffff
		_begin_load()
	_mark("planet")
	_finish_load()
	_mark("finish_load")
	_scan -= delta
	if _scan <= 0.0 and _scan_at >= _scan_list.size():
		_scan = SCAN_EVERY
		_begin_scan()
	_mark("begin_scan")
	_scan_some()
	_mark("scan_some")
	_read_some()
	_mark("read_some")
	_quiet += delta
	_since += delta
	var focus: Vector2 = api.world.focus()
	var quick := bool(_values.get("responsive", true))
	_mark("focus")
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
	if not _load_task.is_empty() and _centre == Vector2.INF:
		# The kept field near the focus is being read: it shows at once when it is (CACHE_WAIT at most).
		_load_wait += delta
		if _load_wait < CACHE_WAIT:
			return
	if _centre == Vector2.INF and bool(_values.get("quick_start", true)):
		# "Hills at once on start": the hills alone (and what's read so far), the rest once read.
		var unread := _near_unread(_focus_chunk())
		_start_job(focus, ahead, true)
		_provisional = unread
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
	if _provisional and not due:
		# A kept field or the hills alone shown: the real one once the near ground is read.
		if _near_unread(_focus_chunk()) and _waited < MAX_WAIT_CALM:
			return
		min_gap = 0.0
	elif not due and not _patch_only() and bool(_values.get("batch_changes", true)) and _centre != Vector2.INF \
			and not _quick_redo():
		# A whole new field for cliffs, water or many buildings: once things are calm. (Cliffs or water in a
		# few chunks close together, worked out in a window, go after the quick waits: _quick_redo.)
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


## "Terraces with their cliffs": only cliffs or water (and buildings) changed, in chunks close together, so the
## field's job redoes them in a window (heights.gd's window_for), cheap enough not to wait for calm.
func _quick_redo() -> bool:
	if _wide or _redo_chunks.is_empty() or not bool(_values.get("quick_terraces", true)) \
			or not bool(_values.get("window_redo", true)):
		return false
	var lo := Vector2i(1 << 30, 1 << 30)
	var hi := -lo
	for c in _redo_chunks:
		lo = lo.min(c)
		hi = hi.max(c)
	var box := hi - lo + Vector2i.ONE
	return maxi(box.x, box.y) <= QUICK_CHUNKS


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
		for d in [_wet, _cliffs, _pads, _wet_sigs, _cliff_sigs, _pad_sigs, _pad_packs]:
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
			if _keep(_pads, _pad_sigs, c, pads, _sig(pads), true) and bool(_values.get("pad_cache", true)):
				_pack_pads(c)
	if _queue_at >= _queue.size():
		_queue.clear()
		_queue_at = 0


## What a chunk holds of one kind, kept when it changed: a change is a different signature (the
## same items in another order are no change, and keep the order first read, so the field made
## from them stays the same to the last bit).
func _keep(lists: Dictionary, sigs: Dictionary, c: Vector2i, value, sig: Array, pads := false) -> bool:
	if sig == sigs.get(c, NO_SIG):
		return false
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
	return true


## "Buildings kept per chunk": chunk `c`'s buildings as position, half size pairs (or none), beside its list.
func _pack_pads(c: Vector2i) -> void:
	var list: Array = _pads.get(c, [])
	if list.is_empty():
		_pad_packs.erase(c)
		return
	var v := PackedVector2Array()
	v.resize(list.size() * 2)
	for k in list.size():
		v[k * 2] = list[k][0]
		v[k * 2 + 1] = list[k][1]
	_pad_packs[c] = v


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
	j.window = bool(_values.get("window_redo", true))
	if j.origin != _origin and _layers != null and _centre != Vector2.INF:
		# The field moves: the place it leaves written to disk and kept in memory, and the place it goes
		# to taken from memory or disk if it was there before (its stages reused where unchanged).
		_save_field()
		_mark("job: save_field")
		_keep_place(_origin, _layers)
		_mark("job: keep_place")
		_saved_here = false
	var back = _kept.get(j.origin)
	if back != null:
		_kept.erase(j.origin)
		_kept_order.erase(j.origin)
		j.layers = back
	else:
		j.layers = _layers
		if j.origin != _origin and bool(_values.get("disk_cache", true)) and _map_dir() != "":
			var path := FieldCache.file_for(_map_dir(), j.origin)
			if FileAccess.file_exists(path):
				j.set_meta(&"disk", [path, _settings_key()])
	_layers = null  # the job's while it runs
	_provisional = false
	if j.origin == _origin and _patch_only():
		j.patch_rects = _pad_rects.duplicate()
	_full = false
	_wide = false
	_redo_chunks.clear()
	_pad_rects.clear()
	# Shallow copies (a base's tens of thousands of buildings are gathered on the worker, not here):
	# a chunk's list is only ever replaced here, never changed in place.
	var level := bool(_values.get("level_buildings", true))
	_mark("job: setup")
	var inputs := [_wet.duplicate(), _wet_sigs.duplicate(), _cliffs.duplicate(), _cliff_sigs.duplicate(),
		_pads.duplicate() if level else {}, _pad_sigs.duplicate() if level else {},
		_pad_packs.duplicate() if level and bool(_values.get("pad_cache", true)) else null]
	_mark("job: inputs")
	_job = j
	_origin = j.origin
	_centre = j.origin + Vector2(span, span) * 0.5
	_dirty = false
	_waited = 0.0
	_since = 0.0
	_task = Jobs.start(_jobs(), _gather_and_run.bind(j, inputs), urgent, "Terrain Elevation heights")
	_mark("job: add_task")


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
			j.wet_chunk_sigs[c] = wet_sigs[c]
			_add_sig(wet_sig, wet_sigs[c])
	var cliff_sig := [0, 0, 0]
	for c in cliffs:
		if area.has_point(Vector2(c) * 32.0):
			j.cliffs.append_array(cliffs[c])
			j.cliff_chunk_sigs[c] = cliff_sigs[c]
			_add_sig(cliff_sig, cliff_sigs[c])
	j.wet_sig = PackedInt64Array(wet_sig)
	j.cliffs_sig = PackedInt64Array(cliff_sig)
	var pad_sigs: Dictionary = inputs[5]
	var pad_sig := [0, 0, 0]
	var packs = inputs[6]  # "Buildings kept per chunk": each chunk's packed pairs (null: off)
	for c in pads:
		if area.has_point(Vector2(c) * 32.0):
			if packs == null:
				j.pads.append_array(pads[c])
			elif packs.has(c):
				j.pad_pairs.append_array(packs[c])
			else:  # (read before the setting was on)
				for p in pads[c]:
					j.pad_pairs.append(p[0])
					j.pad_pairs.append(p[1])
			_add_sig(pad_sig, pad_sigs[c])
	j.pads_sig = PackedInt64Array(pad_sig)
	if j.has_meta(&"disk"):
		# The place was kept on disk: its stages, where made from what this field has, aren't redone.
		var disk: Array = j.get_meta(&"disk")
		var got := FieldCache.read(str(disk[0]), disk[1])
		if not got.is_empty() and got["origin"] == j.origin:
			j.layers = got["layers"]
			j.redone.append("read from disk")
	j.run()


func _finish_job() -> void:
	if _job == null or not Jobs.is_done(_task):
		return
	Jobs.finish(_task)
	_mark("done: wait")
	var j := _job
	_job = null
	_task = []
	_layers = j.layers
	if j.unchanged:
		return  # buildings changed, no height did: nothing to send
	if j.image != null and not _shown_key.is_empty() and j.field_key == _shown_key:
		_field_note("hills round %s: as shown (kept), not sent again; %s, %d ms" % [str(_centre), ", ".join(j.redone), j.millis])
		return
	if j.image != null and api.in_game() and bool(_values.get("enabled", true)) and not api.world.on_platform():
		_shown_key = j.field_key
		_unsaved = true
		if not _saved_here:
			_save_since = 0.0  # a place's first: SAVE_FIRST after it shows
		# Zenith 0.2.x reads the field's range from here instead of measuring every texel again.
		j.image.set_meta(&"lift_range", j.lift)
		# And (a newer one still) fades it in over the last, so new hills rise instead of popping up.
		var fade := float(_values.get("fade_in", 0.6))
		if fade > 0.0 and j.patched == 0:  # a patch is a few small spots: no fade (one upload, not two)
			j.image.set_meta(&"fade_in", fade)
		_mark("done: before set")
		api.terrain.set_heights(j.image, j.origin, Heights.STEP)
		_mark("done: set_heights")
		_field_note("hills drawn round %s: %d cliffs, %d chunks with water, %d buildings; %s worked out, %d ms" % [
			str(_centre), j.cliffs.size(), j.wet_chunks.size(), j.pad_pairs.size() / 2,
			", ".join(j.redone) if not j.redone.is_empty() else "nothing", j.millis])
		_mark("done: note")


## A field's line for Zenith's log: only with the setting `field_notes` (and the first field of a game,
## so the log still says the hills came). Zenith prints a note on the main thread, and a print waits
## for the log's write: with Zenith's output going to a file on a hard disk, each took 0.1-1 s.
func _field_note(text: String) -> void:
	if bool(_values.get("field_notes", false)) or not _noted:
		_noted = true
		api.note(text)


func _wait_job() -> void:
	if _job != null:
		Jobs.finish(_task)
		_layers = _job.layers
		_job = null
		_task = []


## Where jobs run: Zenith's api.jobs ("Work on Zenith's job threads") or null (Godot's pool).
func _jobs():
	return Jobs.zenith_jobs(api) if bool(_values.get("zenith_jobs", true)) else null


# --- Kept fields (0.1.10) ------------------------------------------------------------------------

## What a kept field must have been made with to be shown (the stages' keys decide the rest).
func _settings_key() -> Array:
	var ch := int(api.terrain.channels()) if api.terrain.has_method("channels") else 2
	return [_seed, float(_values.get("height", 6.0)), float(_values.get("hill_size", 192.0)),
		float(_values.get("detail", 1.0)), float(_values.get("shore", 28.0)), float(_values.get("cliff_height", 2.2)),
		bool(_values.get("cliff_seat", true)), bool(_values.get("cliff_trace", true)), bool(_values.get("cliff_ground", true)),
		ch, bool(_values.get("level_buildings", true))]


## This map's folder of kept fields ("" outside a game): by the save (or the server's address) and the
## planet, as the hills' seed is.
func _map_dir() -> String:
	if _planet == "" or api.storage == null:
		return ""
	return _cache_root().path_join("%08x" % _seed)


func _cache_root() -> String:
	return str(api.storage.folder()).path_join("fields")


## A place the field leaves, kept in memory (KEEP_PLACES at most, the oldest dropped).
func _keep_place(origin: Vector2, l: Heights.Layers) -> void:
	if not bool(_values.get("memory_cache", true)) or l == null or l.hills.is_empty():
		return
	if not _kept.has(origin):
		_kept_order.append(origin)
	_kept[origin] = l.copy(false)
	while _kept_order.size() > KEEP_PLACES:
		_kept.erase(_kept_order.pop_front())


## A start: the kept field nearest the focus, if one is near enough to stay, read on a worker.
func _begin_load() -> void:
	if not bool(_values.get("disk_cache", true)) or _map_dir() == "" or not api.in_game():
		return
	var path := FieldCache.nearest(_map_dir(), api.world.focus(), RECENTRE)
	if path == "":
		return
	_load_out = {}
	_load_wait = 0.0
	_load_task = Jobs.start(_jobs(), _read_kept.bind(path, _settings_key(), _load_out), true, "Terrain Elevation kept hills")


## The kept field read: shown at once if no field is yet, then worked out again from today's ground.
func _finish_load() -> void:
	if _load_task.is_empty() or not Jobs.is_done(_load_task):
		return
	Jobs.finish(_load_task)
	_load_task = []
	var got := _load_out
	_load_out = {}
	if got.is_empty() or _centre != Vector2.INF or _job != null:
		return
	var span := Heights.SIZE * Heights.STEP
	var origin: Vector2 = got["origin"]
	var centre := origin + Vector2(span, span) * 0.5
	if api.world.focus().distance_to(centre) > RECENTRE:
		return
	var image: Image = got["image"]
	image.set_meta(&"lift_range", got["lift"])
	api.terrain.set_heights(image, origin, Heights.STEP)
	_origin = origin
	_centre = centre
	_layers = got["layers"]
	_shown_key = got["field_key"]
	_provisional = true
	_full = true
	if not _dirty:
		_waited = 0.0
	_dirty = true
	_since = 0.0
	_field_note("hills kept on disk drawn round %s; worked out again once the ground near is read" % str(centre))


static func _read_kept(path: String, settings: Array, out: Dictionary) -> void:
	FieldCache.read_into(path, settings, out)


func _wait_load() -> void:
	if not _load_task.is_empty():
		Jobs.finish(_load_task)
		_load_task = []
		_load_out = {}


## The field shown queued to be written to disk, if it changed since it last was.
func _save_field() -> void:
	if not _unsaved or _provisional or _layers == null or _layers.out_data.is_empty() or _centre == Vector2.INF:
		return  # (a field shown before the near ground was read isn't worth keeping)
	_unsaved = false
	_save_since = 0.0
	_saved_here = true
	if not bool(_values.get("disk_cache", true)) or _map_dir() == "":
		return
	var done: Array = _written.get(_map_dir(), [])
	if bool(_values.get("disk_overlap", true)) and _covered(done, _origin):
		return  # "Fewer kept places on disk": one written this session holds most of it
	if not done.has(_origin):
		done.append(_origin)
		_written[_map_dir()] = done
	var ch := _layers.out_data.size() / (Heights.SIZE * Heights.SIZE)
	_saves.append([FieldCache.file_for(_map_dir(), _origin), _settings_key(), _origin, ch, _shown_key, _layers.copy(true)])
	while _saves.size() > 3:
		_saves.pop_front()


## Whether another place in `done` (field corners written this session) covers OVERLAP_SKIP of the one at
## `origin` (the same place is written again: its file is replaced, no more room taken).
static func _covered(done: Array, origin: Vector2) -> bool:
	for o in done:
		if o != origin and FieldCache.overlap(o, origin) >= OVERLAP_SKIP:
			return true
	return false


## Every frame: the field written now and then while it changes, one write at a time on a worker.
func _save_some(delta: float) -> void:
	_save_since += delta
	if _unsaved and _save_since >= (SAVE_EVERY if _saved_here else SAVE_FIRST) and _job == null:
		_save_field()
	if not _save_task.is_empty():
		if not Jobs.is_done(_save_task):
			return
		Jobs.finish(_save_task)
		_save_task = []
	if _saves.is_empty():
		return
	var s: Array = _saves.pop_front()
	_save_task = Jobs.start(_jobs(), _write_saved.bind(s, _cache_root(), _cap_bytes()), false, "Terrain Elevation keeping hills")


func _cap_bytes() -> int:
	return int(float(_values.get("disk_cache_mb", 512.0)) * 1048576.0)


static func _write_saved(s: Array, root: String, cap: int) -> void:
	FieldCache.write(str(s[0]), s[1], s[2], int(s[3]), s[4], s[5], root, cap)


## The writes waiting done now (the add-on stopping).
func _flush_saves() -> void:
	if not _save_task.is_empty():
		Jobs.finish(_save_task)
		_save_task = []
	if api == null or api.storage == null:
		_saves.clear()
		return
	for s in _saves:
		_write_saved(s, _cache_root(), _cap_bytes())
	_saves.clear()
