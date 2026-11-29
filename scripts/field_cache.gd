extends RefCounted
## Finished fields kept on disk ("Keep hills on disk", 0.1.10), so a start or a return to a place shows
## its hills at once and the next field works out only what changed there.
##
## One file a field, `<root>/<map>/<x>_<y>.field` (the field's first corner in tiles), in the add-on's data
## folder in Zenith's user data (api.storage.folder()/fields). Zstd-compressed Godot variants: first a small
## header (format version, the settings the field was made with, its corner), then the field's stages
## (heights.gd's Layers: the hills' noise, the cliffs' terraces, the water's distances, the ground) with
## what each was made from, and the image Zenith was given. The stages' own keys decide what a later
## field reuses, so a kept field whose cliffs, water or buildings changed since is only shown until the
## field made from today's is ready. Whole folder bounded (`cap` bytes): the oldest written go first.
## Static functions only, safe on a worker thread (each opens its own files).

const Heights := preload("heights.gd")
const VERSION := 1
const EXT := ".field"


static func file_for(dir: String, origin: Vector2) -> String:
	return dir.path_join("%d_%d%s" % [int(origin.x), int(origin.y), EXT])


## The kept field in `dir` whose middle is nearest `focus` and within `reach` tiles of it, "" for none.
static func nearest(dir: String, focus: Vector2, reach: float) -> String:
	var d := DirAccess.open(dir)
	if d == null:
		return ""
	var span := Heights.SIZE * Heights.STEP
	var best := ""
	var best_d := reach
	for name in d.get_files():
		if not name.ends_with(EXT):
			continue
		var parts := name.trim_suffix(EXT).split("_")
		if parts.size() != 2 or not parts[0].is_valid_int() or not parts[1].is_valid_int():
			continue
		var mid := Vector2(int(parts[0]), int(parts[1])) + Vector2(span, span) * 0.5
		var dist := mid.distance_to(focus)
		if dist <= best_d:
			best_d = dist
			best = dir.path_join(name)
	return best


## Writes a field (written whole to a .tmp first, then put in place), then drops the oldest fields
## under `root` past `cap` bytes. False when it can't be written.
static func write(path: String, settings: Array, origin: Vector2, channels: int, field_key: Array, l: Heights.Layers,
		root: String, cap: int) -> bool:
	if l == null or l.out_data.size() != Heights.SIZE * Heights.SIZE * channels:
		return false
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f := FileAccess.open_compressed(path + ".tmp", FileAccess.WRITE, FileAccess.COMPRESSION_ZSTD)
	if f == null:
		return false
	f.store_var({"version": VERSION, "settings": settings, "origin": origin})
	f.store_var({"channels": channels, "field_key": field_key, "lift": l.lift,
		"hills_key": l.hills_key, "hills": l.hills, "cliffs_key": l.cliffs_key, "raise": l.raise, "near": l.near,
		"water_key": l.water_key, "water": l.water, "base_key": l.base_key, "ground": l.ground, "full": l.full,
		"out_data": l.out_data, "cliff_chunks": l.cliff_chunks, "wet_chunks": l.wet_chunks})
	f.close()
	if FileAccess.file_exists(path):
		DirAccess.remove_absolute(path)
	if DirAccess.rename_absolute(path + ".tmp", path) != OK:
		return false
	prune(root, cap)
	return true


## How much of the field with its corner at `a` the one at `b` covers (0-1; the same place: 1).
static func overlap(a: Vector2, b: Vector2) -> float:
	var span := Heights.SIZE * Heights.STEP
	var w := maxf(span - absf(a.x - b.x), 0.0)
	var h := maxf(span - absf(a.y - b.y), 0.0)
	return w * h / (span * span)


## A kept field, read back: {origin, channels, field_key, lift, layers, image}; {} when there is none,
## it can't be read, or it was made with other settings (`settings`) or by another version.
static func read(path: String, settings: Array) -> Dictionary:
	if not FileAccess.file_exists(path):
		return {}
	var f := FileAccess.open_compressed(path, FileAccess.READ, FileAccess.COMPRESSION_ZSTD)
	if f == null:
		return {}
	var head = f.get_var()
	if not head is Dictionary or int(head.get("version", 0)) != VERSION or head.get("settings") != settings:
		return {}
	var body = f.get_var()
	if not body is Dictionary:
		return {}
	var n := Heights.SIZE * Heights.SIZE
	var channels := int(body.get("channels", 2))
	var data = body.get("out_data")
	if not data is PackedFloat32Array or data.size() != n * channels:
		return {}
	var l := Heights.Layers.new()
	for k in ["hills_key", "cliffs_key", "water_key", "base_key"]:
		var v = body.get(k)
		if not v is Array:
			return {}
		l.set(k, v)
	for k in ["hills", "raise", "near", "ground", "full"]:
		var v = body.get(k)
		if not v is PackedFloat32Array or v.size() != n:
			return {}
		l.set(k, v)
	var water = body.get("water")
	l.water = water if water is PackedFloat32Array else PackedFloat32Array()
	# (0.1.13: each chunk's cliffs and water signature, for a window's redo; a file without them: not known.)
	var cc = body.get("cliff_chunks")
	l.cliff_chunks = cc if cc is Dictionary else null
	var wc = body.get("wet_chunks")
	l.wet_chunks = wc if wc is Dictionary else null
	var lift = body.get("lift")
	l.lift = lift if lift is Vector2 else Vector2.ZERO
	# No output kept in the stages: the next field builds its own (a patch needs the whole field's).
	var fmt := Image.FORMAT_RGBF if channels >= 3 else Image.FORMAT_RGF
	var key = body.get("field_key")
	return {"origin": head.get("origin"), "channels": channels, "field_key": key if key is Array else [],
		"lift": l.lift, "layers": l, "image": Image.create_from_data(Heights.SIZE, Heights.SIZE, false, fmt, data.to_byte_array())}


## read() into `out` (for a worker task).
static func read_into(path: String, settings: Array, out: Dictionary) -> void:
	out.merge(read(path, settings), true)


## The oldest written fields under `root` (each map's folder) dropped while they come to more than `cap`
## bytes.
static func prune(root: String, cap: int) -> void:
	var files: Array = []  # [modified time, bytes, path]
	var total := 0
	var top := DirAccess.open(root)
	if top == null:
		return
	for sub in top.get_directories():
		var dir := root.path_join(sub)
		var d := DirAccess.open(dir)
		if d == null:
			continue
		for name in d.get_files():
			if not name.ends_with(EXT):
				continue
			var path := dir.path_join(name)
			var f := FileAccess.open(path, FileAccess.READ)
			if f == null:
				continue
			var size := f.get_length()
			f.close()
			files.append([FileAccess.get_modified_time(path), size, path])
			total += size
	if total <= cap:
		return
	files.sort_custom(func(a, b): return int(a[0]) < int(b[0]))
	for e in files:
		if total <= cap:
			break
		if DirAccess.remove_absolute(str(e[2])) == OK:
			total -= int(e[1])
