extends SceneTree
## 0.1.13, "Redo only round changes": cliffs or water changed in a few chunks are worked out again in a window
## round those chunks (heights.gd's _cliffs_windowed, _water_windowed) instead of over the whole grid. Checks,
## for the GDScript and the native maths, that the field so made is the field a whole redo makes, to the last
## float (the cliffs' terraces and tint too; the water's distances wherever a shore can reach), for cliffs
## added, removed and changed, at the grid's edge, the first cliffs in a field, water added and removed, both
## at once, two windows one after the other, and that a change too spread out takes the whole grid.
## Prints each case's time both ways.
## Run from Zenith's client folder (the native half needs its native library; without it, GDScript only):
##   godot --headless --audio-driver Dummy --path client -s <this add-on>/tests/window_test.gd

const Heights := preload("../scripts/heights.gd")
const Main := preload("../main.gd")

const ORIENTATIONS := ["west-to-east", "east-to-west", "north-to-south", "south-to-north",
	"west-to-north", "north-to-east", "east-to-south", "south-to-west", "west-to-south", "south-to-east",
	"east-to-north", "north-to-west", "none-to-east", "west-to-none", "none-to-south", "north-to-none"]
const ORIGIN := Vector2(-640.0, -384.0)
const FAR := 49.0  # texels: past this a water distance can't change a shore (heights.gd's WATER_REACH)

var fails := 0
var rng := RandomNumberGenerator.new()


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	if not ok:
		fails += 1


func _initialize() -> void:
	var natives: Array = [null]
	var lib = load("res://scripts/native_library.gd")
	if lib != null and lib.ensure() and ClassDB.class_exists("TerrainFieldNative"):
		natives.append(ClassDB.instantiate("TerrainFieldNative"))
	else:
		print("window_test: no TerrainFieldNative here: GDScript only")
	for native in natives:
		_cases(native, "native" if native != null else "GDScript")
	_window_sizes()
	print("window_test: %s" % ("PASS" if fails == 0 else "FAILS %d" % fails))
	quit(1 if fails else 0)


func _cases(native, path: String) -> void:
	rng.seed = 20261129
	var cliffs := _some_cliffs()
	var wet := _some_water()
	var pads := []
	for k in 2000:
		var half := Vector2(rng.randi_range(1, 5) * 0.5, rng.randi_range(1, 5) * 0.5)
		pads.append([Vector2(rng.randf_range(-600.0, 800.0), rng.randf_range(-300.0, 1000.0)).snapped(Vector2(0.5, 0.5)), half])
	var base := _job(cliffs, wet, pads, native, null, false)
	base.run()

	# Cliffs added in a chunk that had none (a chain across two chunks), in the field's middle.
	var added := cliffs.duplicate()
	_add_chain(added, Vector2(100.0, 300.5), "west-to-east", 12)
	_compare(base, added, wet, pads, native, path + ", cliffs added")
	# A chunk's cliffs gone (a cliff explosive).
	var gone := cliffs.duplicate()
	var some: Vector2i = gone.keys()[gone.size() / 2]
	gone.erase(some)
	_compare(base, gone, wet, pads, native, path + ", a chunk's cliffs gone %s" % some)
	# One cliff in a chunk turned.
	var turned := cliffs.duplicate()
	var c2: Vector2i = turned.keys()[3]
	var list: Array = turned[c2].duplicate()
	list[0] = [list[0][0], Main._high_side("north-to-west"), "north-to-west"]
	turned[c2] = list
	_compare(base, turned, wet, pads, native, path + ", a cliff turned in %s" % c2)
	# At the grid's corner (the window against the grid's edge).
	var edge := cliffs.duplicate()
	_add_chain(edge, ORIGIN + Vector2(6.0, 10.5), "north-to-south", 6)
	_compare(base, edge, wet, pads, native, path + ", cliffs at the grid's corner")
	# Water: a pond in a dry chunk, and a wet chunk gone.
	var pond := wet.duplicate()
	pond[Vector2i(10, 12)] = _pond(Vector2(16.0, 16.0), 9.0)
	_compare(base, cliffs, pond, pads, native, path + ", a pond added")
	var by_lake := wet.duplicate()  # (its shore meets the lake's: the window's margin counts)
	by_lake[Vector2i(5, -1)] = _pond(Vector2(10.0, 16.0), 6.0)
	_compare(base, cliffs, by_lake, pads, native, path + ", a pond by the lake")
	var dried := wet.duplicate()
	dried.erase(dried.keys()[0])
	_compare(base, cliffs, dried, pads, native, path + ", a wet chunk gone")
	# Both at once, and then a second window over the first.
	var both := _compare(base, added, pond, pads, native, path + ", cliffs and a pond")
	var more := added.duplicate()
	_add_chain(more, Vector2(140.0, 330.5), "south-to-north", 5)
	_compare(both, more, pond, pads, native, path + ", a second window over the first")
	# Spread out (chunks far apart): the whole grid, as before.
	var spread := cliffs.duplicate()
	_add_chain(spread, Vector2(-500.0, -300.5), "west-to-east", 3)
	_add_chain(spread, Vector2(700.0, 1000.5), "west-to-east", 3)
	var s := _compare(base, spread, wet, pads, native, path + ", spread out")
	check(s != null and s.cliff_window == 0 and Array(s.redone).has("cliffs"), path + ", spread out: the whole grid (%s)" % ", ".join(s.redone))
	# The first cliffs in a field without any.
	var bare := _job({}, wet, pads, native, null, false)
	bare.run()
	var first := {}
	_add_chain(first, Vector2(20.0, 40.5), "east-to-west", 8)
	_compare(bare, first, wet, pads, native, path + ", the first cliffs in a field")


## The windowed job and a whole redo of the same change, each from `from`'s stages: the same field.
func _compare(from: Heights, cliffs: Dictionary, wet: Dictionary, pads: Array, native, what: String) -> Heights:
	var win := _job(cliffs, wet, pads, native, from.layers.copy(true), true)
	win.run()
	var whole := _job(cliffs, wet, pads, native, from.layers.copy(true), false)
	whole.run()
	var a := win.image.get_data().to_float32_array() if win.image != null else PackedFloat32Array()
	var b := whole.image.get_data().to_float32_array() if whole.image != null else PackedFloat32Array()
	var differ := 0
	var worst := 0.0
	if a.size() != b.size() or a.is_empty():
		differ = -1
	else:
		for k in a.size():
			if a[k] != b[k]:
				differ += 1
				worst = maxf(worst, absf(a[k] - b[k]))
	var lw := win.layers
	var lf := whole.layers
	var stages := lw.raise == lf.raise and lw.near == lf.near and lw.ground == lf.ground and lw.full == lf.full
	var water_ok := _water_same(lw.water, lf.water)
	var windowed := win.cliff_window > 0 or win.water_window > 0
	check(differ == 0 and stages and water_ok and win.lift == whole.lift,
		"%s: %s floats differ (largest %s), stages %s, water %s; window %s (%s); %d ms, whole %d ms" % [what,
			str(differ), str(worst), "same" if stages else "DIFFER", "same" if water_ok else "DIFFERS",
			"used" if windowed else "not used", ", ".join(win.redone), win.millis, whole.millis])
	return win


## Water distances the same wherever a shore can reach (past it, both past it).
func _water_same(a: PackedFloat32Array, b: PackedFloat32Array) -> bool:
	if a.size() != b.size():
		return false
	for k in a.size():
		if a[k] != b[k] and (a[k] <= FAR or b[k] <= FAR):
			return false
	return true


## heights.gd's window_for: the window's size for one chunk and its share of the grid.
func _window_sizes() -> void:
	var w := Heights.window_for(ORIGIN, [Vector2i(5, 10)], 14, Heights.WINDOW_REACH, Heights.WINDOW_MARGIN)
	var win: Rect2i = w[1]
	var out: Rect2i = w[0]
	var share := float(Heights.SIZE * Heights.SIZE) / float(win.get_area())
	print("one chunk's cliffs: window %d x %d (%.1fx fewer texels than the grid), taken from %d x %d" % [
		win.size.x, win.size.y, share, out.size.x, out.size.y])
	check(win.size.x == win.size.y and win.encloses(out.grow(Heights.WINDOW_MARGIN).intersection(Rect2i(0, 0, Heights.SIZE, Heights.SIZE))),
		"window square and round its texels")
	check(Heights.window_for(ORIGIN, [Vector2i(-100, -100)], 14, 52, 52) == [Rect2i()], "a chunk outside the grid: nothing to do")
	check(Heights.window_for(ORIGIN, [Vector2i(-15, -8), Vector2i(20, 30)], 14, 52, 52).is_empty(), "far apart: no window")


func _job(cliffs: Dictionary, wet: Dictionary, pads: Array, native, layers: Heights.Layers, window: bool) -> Heights:
	var j := Heights.new()
	j.origin = ORIGIN
	j.noise_seed = 1234567
	j.cliff_height = 2.2
	j.channels = 3
	j.native = native
	j.window = window
	j.layers = layers
	var sig := [0, 0, 0]
	for c in cliffs:
		j.cliffs.append_array(cliffs[c])
		var s := Main._sig(cliffs[c])
		j.cliff_chunk_sigs[c] = s
		Main._add_sig(sig, s)
	j.cliffs_sig = PackedInt64Array(sig)
	var wsig := [0, 0, 0]
	for c in wet:
		j.wet_chunks[c] = wet[c]
		var h := hash([c, wet[c]])
		j.wet_chunk_sigs[c] = [1, h, h]
		Main._add_sig(wsig, [1, h, h])
	j.wet_sig = PackedInt64Array(wsig)
	j.pads = pads
	return j


## Cliffs by chunk, as main.gd keeps them: chains (a cliff every 4 tiles) and loose ones of every orientation.
func _some_cliffs() -> Dictionary:
	var by := {}
	for chain in 40:
		var at := Vector2(rng.randi_range(-150, 200) * 4.0, rng.randi_range(-100, 250) * 4.0 + 0.5)
		_add_chain(by, at, ORIENTATIONS[rng.randi_range(0, 3)], rng.randi_range(4, 30))
	for k in 400:
		var o: String = ORIENTATIONS[rng.randi_range(0, ORIENTATIONS.size() - 1)]
		_add(by, [Vector2(rng.randi_range(-150, 200) * 4.0, rng.randi_range(-100, 250) * 4.0 + 0.5), Main._high_side(o), o])
	return by


func _add_chain(by: Dictionary, at: Vector2, o: String, count: int) -> void:
	var up := Main._high_side(o)
	var run := Vector2(-up.y, up.x)
	for k in count:
		_add(by, [at + run * 4.0 * k, up, o])


## A cliff into its chunk's list (a new list: the dictionaries share them between cases).
func _add(by: Dictionary, cliff: Array) -> void:
	var p: Vector2 = cliff[0]
	var c := Vector2i(floori(p.x / 32.0), floori(p.y / 32.0))
	var list: Array = by.get(c, []).duplicate()
	list.append(cliff)
	by[c] = list


func _some_water() -> Dictionary:
	var wet := {}
	for cy in range(-4, 3):
		for cx in range(-3, 5):
			var kinds := PackedByteArray()
			kinds.resize(32 * 32)
			var any := false
			for ty in 32:
				for tx in 32:
					var p := Vector2(cx * 32 + tx, cy * 32 + ty)
					if p.distance_to(Vector2(30.0, -20.0)) < 70.0 + 20.0 * sin(p.x * 0.05):
						kinds[ty * 32 + tx] = 1
						any = true
			if any:
				wet[Vector2i(cx, cy)] = kinds
	return wet


func _pond(mid: Vector2, r: float) -> PackedByteArray:
	var kinds := PackedByteArray()
	kinds.resize(32 * 32)
	for ty in 32:
		for tx in 32:
			if Vector2(tx + 0.5, ty + 0.5).distance_to(mid) < r:
				kinds[ty * 32 + tx] = 1
	return kinds
