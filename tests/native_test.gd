extends SceneTree
## Checks scripts/heights.gd's native path ("Fast native maths": Zenith's TerrainFieldNative) against
## its GDScript on the same inputs: hills, cliffs (each way of seating and tracing them), water,
## buildings, both channel counts, a moved field and a patch over a native field. Prints the largest
## difference (0: the same floats) and each path's time.
## Run from Zenith's client folder (it loads Zenith's native library):
##   godot --headless --audio-driver Dummy --path client -s <this add-on>/tests/native_test.gd

const Heights := preload("../scripts/heights.gd")
const Main := preload("../main.gd")

const ORIENTATIONS := ["west-to-east", "east-to-west", "north-to-south", "south-to-north",
	"west-to-north", "north-to-east", "east-to-south", "south-to-west", "west-to-south", "south-to-east",
	"east-to-north", "north-to-west", "none-to-east", "west-to-none", "none-to-south", "north-to-none"]

var fails := 0


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	if not ok:
		fails += 1


func _initialize() -> void:
	var lib = load("res://scripts/native_library.gd")
	if lib == null or not lib.ensure() or not ClassDB.class_exists("TerrainFieldNative"):
		print("native_test: no TerrainFieldNative here (Zenith's native library): FAIL")
		quit(1)
		return
	var native = ClassDB.instantiate("TerrainFieldNative")
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261122
	var origin := Vector2(-640.0, -384.0)
	var cliffs := []
	# Chains (a cliff every 4 tiles) and loose cliffs of every orientation, clustered as Factorio's are.
	for chain in 40:
		var at := Vector2(rng.randi_range(-150, 200) * 4.0, rng.randi_range(-100, 250) * 4.0 + 0.5)
		var o: String = ORIENTATIONS[rng.randi_range(0, 3)]
		var up := Main._high_side(o)
		var run := Vector2(-up.y, up.x)
		for k in rng.randi_range(4, 30):
			cliffs.append([at + run * 4.0 * k, up, o])
	for k in 400:
		var o: String = ORIENTATIONS[rng.randi_range(0, ORIENTATIONS.size() - 1)]
		cliffs.append([Vector2(rng.randi_range(-150, 200) * 4.0, rng.randi_range(-100, 250) * 4.0 + 0.5), Main._high_side(o), o])
	cliffs.append([Vector2(100.0, 100.5), Vector2(0.0, -1.0)])  # no orientation: a straight run
	var wet := {}
	for cy in range(-4, 3):
		for cx in range(-3, 5):
			var kinds := PackedByteArray()
			kinds.resize(32 * 32)
			for ty in 32:
				for tx in 32:
					var p := Vector2(cx * 32 + tx, cy * 32 + ty)
					if p.distance_to(Vector2(30.0, -20.0)) < 70.0 + 20.0 * sin(p.x * 0.05):
						kinds[ty * 32 + tx] = 1
			wet[Vector2i(cx, cy)] = kinds
	var pads := []
	for k in 4000:
		var half := Vector2(rng.randi_range(1, 5) * 0.5, rng.randi_range(1, 5) * 0.5)
		pads.append([Vector2(rng.randf_range(-600.0, 800.0), rng.randf_range(-300.0, 1000.0)).snapped(Vector2(0.5, 0.5)), half])

	var cases := [[true, true, 3], [true, false, 3], [false, true, 2], [false, false, 3]]
	for c in cases:
		var made := []
		for use_native in [false, true]:
			var j := _job(origin, cliffs, wet, pads, c[0], c[1], c[2])
			j.native = native if use_native else null
			j.run()
			made.append(j)
		_compare(made[0], made[1], "trace %s, seat %s, %d channels" % c)
	# A moved field (the hills copied where the squares overlap) and then a patch over it.
	var moved := []
	for use_native in [false, true]:
		var a := _job(origin, cliffs, wet, pads, true, true, 3)
		a.native = native if use_native else null
		a.run()
		var b := _job(origin + Vector2(128.0, -64.0), cliffs, wet, pads, true, true, 3)
		b.native = a.native
		b.layers = a.layers
		b.run()
		var more := pads.duplicate()
		more.append([Vector2(20.0, 30.0), Vector2(2.5, 2.5)])
		var p := _job(b.origin, cliffs, wet, more, true, true, 3)
		p.native = a.native
		p.layers = b.layers
		p.patch_rects = [Rect2(Vector2(0.0, 0.0), Vector2(32.0, 32.0)).grow(10.5)]
		p.run()
		moved.append([b, p])
	_compare(moved[0][0], moved[1][0], "moved field (%s)" % ", ".join(moved[1][0].redone))
	_compare(moved[0][1], moved[1][1], "patch after it (%s)" % ", ".join(moved[1][1].redone))
	# No cliffs, no water, no pads: hills alone.
	var bare := []
	for use_native in [false, true]:
		var j := _job(origin, [], {}, [], true, true, 3)
		j.native = native if use_native else null
		j.run()
		bare.append(j)
	_compare(bare[0], bare[1], "hills alone")
	print("native_test: %s" % ("PASS" if fails == 0 else "FAILS %d" % fails))
	quit(1 if fails else 0)


func _job(origin: Vector2, cliffs: Array, wet: Dictionary, pads: Array, trace: bool, seat: bool, channels: int) -> Heights:
	var j := Heights.new()
	j.origin = origin
	j.noise_seed = 1234567
	j.cliff_height = 2.2
	j.trace = trace
	j.seat = seat
	j.channels = channels
	j.cliffs = cliffs
	j.cliffs_sig = PackedInt64Array([cliffs.size()])
	j.wet_chunks = wet
	j.wet_sig = PackedInt64Array([wet.size()])
	j.pads = pads
	return j


func _compare(g: Heights, n: Heights, what: String) -> void:
	var gd := g.image.get_data().to_float32_array() if g.image != null else PackedFloat32Array()
	var nd := n.image.get_data().to_float32_array() if n.image != null else PackedFloat32Array()
	var worst := 0.0 if gd.size() == nd.size() and gd.size() > 0 else INF
	var differ := 0
	if gd.size() == nd.size():
		for k in gd.size():
			var d := absf(gd[k] - nd[k])
			if d > 0.0:
				differ += 1
				worst = maxf(worst, d)
	var layers_same: bool = g.layers.hills == n.layers.hills and g.layers.raise == n.layers.raise \
		and g.layers.near == n.layers.near and g.layers.water == n.layers.water \
		and g.layers.ground == n.layers.ground and g.layers.full == n.layers.full
	check(worst == 0.0 and layers_same and g.lift == n.lift and g.redone == n.redone,
		"%s: largest difference %s (%d of %d floats differ), layers %s, lift %s / %s; GDScript %d ms, native %d ms" % [
			what, str(worst), differ, gd.size(), "same" if layers_same else "DIFFER", g.lift, n.lift, g.millis, n.millis])
