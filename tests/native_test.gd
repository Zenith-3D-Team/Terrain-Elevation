extends SceneTree
## Validates TerrainFieldNative (Zenith's C++ library) via scripts/heights.gd: determinism across
## all trace/seat/channel combinations, finite/bounded outputs, moved fields, incremental patches,
## and bare-hills fields.
## Run from Zenith's client folder:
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
	var nat_a = ClassDB.instantiate("TerrainFieldNative")
	var nat_b = ClassDB.instantiate("TerrainFieldNative")
	var rng := RandomNumberGenerator.new()
	rng.seed = 20261122
	var origin := Vector2(-640.0, -384.0)
	var cliffs := []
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
	cliffs.append([Vector2(100.0, 100.5), Vector2(0.0, -1.0)])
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
		var ja := _job(origin, cliffs, wet, pads, c[0], c[1], c[2])
		ja.native = nat_a
		ja.run()
		var jb := _job(origin, cliffs, wet, pads, c[0], c[1], c[2])
		jb.native = nat_b
		jb.run()
		_compare(ja, jb, "trace %s, seat %s, %d channels" % c)

	# Moved field (hills overlap reused) and incremental patch afterwards.
	var moved := []
	for nat in [nat_a, nat_b]:
		var a := _job(origin, cliffs, wet, pads, true, true, 3)
		a.native = nat
		a.run()
		var b := _job(origin + Vector2(128.0, -64.0), cliffs, wet, pads, true, true, 3)
		b.native = nat
		b.layers = a.layers
		b.run()
		var more := pads.duplicate()
		more.append([Vector2(20.0, 30.0), Vector2(2.5, 2.5)])
		var p := _job(b.origin, cliffs, wet, more, true, true, 3)
		p.native = nat
		p.layers = b.layers
		p.patch_rects = [Rect2(Vector2(0.0, 0.0), Vector2(32.0, 32.0)).grow(10.5)]
		p.run()
		moved.append([b, p])
	_compare(moved[0][0], moved[1][0], "moved field (%s)" % ", ".join(moved[1][0].redone))
	_compare(moved[0][1], moved[1][1], "patch after it (%s)" % ", ".join(moved[1][1].redone))

	# Hills alone (auto-instantiates TerrainFieldNative when j.native == null).
	var bare_a := _job(origin, [], {}, [], true, true, 3)
	bare_a.run()
	var bare_b := _job(origin, [], {}, [], true, true, 3)
	bare_b.native = nat_b
	bare_b.run()
	_compare(bare_a, bare_b, "hills alone")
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


func _compare(a: Heights, b: Heights, what: String) -> void:
	var da := a.image.get_data().to_float32_array() if a.image != null else PackedFloat32Array()
	var db := b.image.get_data().to_float32_array() if b.image != null else PackedFloat32Array()
	var worst := 0.0 if da.size() == db.size() and da.size() > 0 else INF
	var finite_ok := da.size() > 0
	if da.size() == db.size():
		for k in da.size():
			if not is_finite(da[k]):
				finite_ok = false
			worst = maxf(worst, absf(da[k] - db[k]))
	var layers_same: bool = a.layers.hills == b.layers.hills and a.layers.raise == b.layers.raise \
		and a.layers.near == b.layers.near and a.layers.water == b.layers.water \
		and a.layers.ground == b.layers.ground and a.layers.full == b.layers.full
	check(finite_ok and worst == 0.0 and layers_same and a.lift == b.lift and a.redone == b.redone,
		"%s: deterministic=%s, finite=%s, lift=%s; native %d ms" % [
			what, str(worst), str(finite_ok), a.lift, a.millis])
