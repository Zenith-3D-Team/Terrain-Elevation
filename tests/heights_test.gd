extends SceneTree
## Checks scripts/heights.gd's cliff step against the table it was tuned to: where the ground stands
## across a straight cliff, as a share of the terrace, for each facing (Factorio's cliffs sit at even x
## and y + 0.5, the texel centres at odd tiles, so each facing has its own phase), with the step on the
## line (0.1.7) and the old one (`seat` off); and the third channel, how near a cliff.
## Run with any Godot 4.4+ project (no add-on API needed), e.g. from Zenith's client folder:
##   godot --headless --path client -s <this add-on>/tests/heights_test.gd

const Heights := preload("../scripts/heights.gd")
const Main := preload("../main.gd")
const FieldCache := preload("../scripts/field_cache.gd")

var fails := 0


func check(ok: bool, what: String) -> void:
	if not ok:
		fails += 1
		print("FAIL: ", what)


## The three chains, 512 tiles apart: [orientation, line point, unit towards the low side].
const CHAINS := [
	["west-to-east", Vector2(0.0, 0.5), Vector2(0.0, 1.0)],  # south-facing (the face looks south)
	["east-to-west", Vector2(512.0, 0.5), Vector2(0.0, -1.0)],  # north-facing
	["north-to-south", Vector2(-512.0, 0.0), Vector2(-1.0, 0.0)],  # north-south (high ground east)
]
const AT := [-1.5, -0.5, 0.0, 0.35, 1.0, 1.75, 2.5]
## Percent of the terrace at AT, tiles from the line towards the low side. Seated: the hard step on
## the line, as worked out for 0.1.7. Old (`seat` off): what 0.1.6's own code gives (the same here).
const SEATED := [[100, 50, 25, 8, 0, 0, 0], [100, 100, 75, 57, 25, 0, 0], [100, 75, 50, 32, 0, 0, 0]]
const OLD := [[95, 81, 73, 68, 51, 30, 8], [95, 92, 73, 59, 34, 14, 10], [95, 77, 61, 49, 28, 20, 12]]


func _field(seat: bool) -> Heights:
	var j := Heights.new()
	j.origin = Vector2(-768.0, -768.0)
	j.cliff_height = 1.0
	j.seat = seat
	j.trace = seat  # old: 0.1.6 as it was (no step along the rock's own line either)
	for ch in CHAINS:
		var up := Main._high_side(ch[0])
		var line: Vector2 = ch[1]
		var run := Vector2(-up.y, up.x)
		for k in range(-12, 13):
			j.cliffs.append([line + run * 4.0 * k, up])
	var raise := PackedFloat32Array()
	raise.resize(Heights.SIZE * Heights.SIZE)
	var near := PackedFloat32Array()
	near.resize(Heights.SIZE * Heights.SIZE)
	j._cliffs(raise, near, Heights.SIZE, j.origin, j.cliffs)
	j.set_meta(&"raise", raise)
	j.set_meta(&"near", near)
	return j


## Bilinear between texel centres, as Zenith's ground_height.gdshaderinc reads the field.
func _sample(j: Heights, f: PackedFloat32Array, p: Vector2) -> float:
	var g := (p - j.origin) / Heights.STEP - Vector2(0.5, 0.5)
	var i := int(floor(g.x))
	var k := int(floor(g.y))
	var fx := g.x - i
	var fy := g.y - k
	var n := Heights.SIZE
	var a := lerpf(f[k * n + i], f[k * n + i + 1], fx)
	var b := lerpf(f[(k + 1) * n + i], f[(k + 1) * n + i + 1], fx)
	return lerpf(a, b, fy)


func _table(seat: bool, want: Array) -> void:
	var j := _field(seat)
	var raise: PackedFloat32Array = j.get_meta(&"raise")
	for c in CHAINS.size():
		var line: Vector2 = CHAINS[c][1]
		var low: Vector2 = CHAINS[c][2]
		var got := []
		for a in AT.size():
			got.append(roundi(_sample(j, raise, line + low * float(AT[a])) * 100.0))
		var ok := true
		for a in AT.size():
			ok = ok and absi(int(got[a]) - int(want[c][a])) <= 2
		print("%s %s: %s" % ["seated" if seat else "old", CHAINS[c][0], str(got)])
		check(ok, "%s %s: ground share %s, want %s" % ["seated" if seat else "old", CHAINS[c][0], str(got), str(want[c])])
	if seat:
		# How near a cliff: full by the rock, gone well out, further on the low side than the high.
		var near: PackedFloat32Array = j.get_meta(&"near")
		for c in CHAINS.size():
			var line: Vector2 = CHAINS[c][1]
			var low: Vector2 = CHAINS[c][2]
			var foot := _sample(j, near, line + low * 1.75)
			var apron := _sample(j, near, line + low * 4.0)
			var crest := _sample(j, near, line - low * 4.0)
			var far := _sample(j, near, line + low * 10.0)
			check(foot > 0.6 and apron > 0.1 and apron > crest and far == 0.0,
				"%s near a cliff: foot %.2f, apron %.2f, crest side %.2f, far %.2f" % [CHAINS[c][0], foot, apron, crest, far])


## A closed chain of cliffs round a plateau with a bay and staircase sides (every piece Factorio has but
## the ends), high ground inside: [[position, orientation], ...] on Factorio's 4-tile cells (x even, y + 0.5).
static func _loop() -> Array:
	var dirs := {"E": Vector2i(1, 0), "W": Vector2i(-1, 0), "N": Vector2i(0, -1), "S": Vector2i(0, 1)}
	var names := {Vector2i(1, 0): "east", Vector2i(-1, 0): "west", Vector2i(0, -1): "north", Vector2i(0, 1): "south"}
	# Anticlockwise on the map (y south), so the inside is on the left: Factorio's high side.
	var walk := "SSSSSSSSSSS" + "ESESES" + "EEEEEEE" + "NNN" + "WNWNWN" + "NNNN" + "EEEE" + "NNNN" + "WWWWWWWWWWW"
	var cells: Array = [Vector2i(-3, 0)]
	for m in walk:
		cells.append(cells[-1] + dirs[m])
	cells.pop_back()  # back at the start
	var out: Array = []
	var n := cells.size()
	for k in n:
		var prev: Vector2i = cells[(k - 1 + n) % n]
		var cur: Vector2i = cells[k]
		var nxt: Vector2i = cells[(k + 1) % n]
		out.append([Vector2(cur.x * 4.0, cur.y * 4.0 + 0.5), "%s-to-%s" % [names[prev - cur], names[nxt - cur]]])
	return out


## The rock's own line at t (0-1) of a piece (Zenith's tools/models/nature/cliffs.py), and the unit
## towards its face (the low side): from Heights.cliff_line, which follows it.
static func _rock_point(line: Array, t: float) -> Array:
	if int(line[0]) == 0:
		var p0: Vector2 = line[1]
		var p1: Vector2 = line[2]
		var dir := (p1 - p0).normalized()
		return [p0.lerp(p1, t), Vector2(-dir.y, dir.x)]
	var c: Vector2 = line[1]
	var d0: Vector2 = (line[2] - c) * 0.5
	var d1: Vector2 = (line[3] - c) * 0.5
	var v := (d0 * cos(t * PI * 0.5) + d1 * sin(t * PI * 0.5))
	var p := c + v * 2.0
	# Low side: away from the corner for an outer piece (high inside the arc), towards it for an inner.
	var up0 := Vector2(d1.y, -d1.x)
	return [p, v if up0.dot(d0) < 0.0 else -v]


## The plateau's ground in front of every piece of the loop: no groove (the ground rising again further
## out from the rock's foot), nothing raised 2 tiles out; 0.1.7's way (trace off) had both.
func _loop_test() -> void:
	var loop := _loop()
	for trace in [true, false]:
		var j := Heights.new()
		j.origin = Vector2(-768.0, -768.0)
		j.cliff_height = 2.5
		j.trace = trace
		for c in loop:
			j.cliffs.append([c[0], Main._high_side(c[1]), c[1]])
		var raise := PackedFloat32Array()
		raise.resize(Heights.SIZE * Heights.SIZE)
		var near := PackedFloat32Array()
		near.resize(Heights.SIZE * Heights.SIZE)
		var t0 := Time.get_ticks_usec()
		j._cliffs(raise, near, Heights.SIZE, j.origin, j.cliffs)
		var ms := (Time.get_ticks_usec() - t0) / 1000.0
		var worst := {}  # kind -> [groove, out 2 tiles, inward pieces]
		var inward := 0
		for c in loop:
			var line := Heights.cliff_line(c[0], c[1])
			check(not line.is_empty(), "a line for %s" % c[1])
			var kind: String = c[1]
			for ti in range(1, 8):
				var rp := _rock_point(line, ti / 8.0)
				var p: Vector2 = rp[0]
				var low: Vector2 = rp[1]
				if _sample(j, raise, p - low * 3.0) > _sample(j, raise, p + low * 3.0):
					inward += 1
				var groove := 0.0
				var least := 1.0e9
				for ri in range(2, 25):  # 0.5 to 6 tiles out
					var v := _sample(j, raise, p + low * ri * 0.25)
					least = minf(least, v)
					groove = maxf(groove, v - least)
				var w: Array = worst.get(kind, [0.0, 0.0])
				worst[kind] = [maxf(w[0], groove), maxf(w[1], _sample(j, raise, p + low * 2.0))]
		var most_groove := 0.0
		for kind in worst:
			most_groove = maxf(most_groove, worst[kind][0])
		print("loop, trace %s (%.0f ms): %s" % [trace, ms, str(worst)])
		check(inward == loop.size() * 7, "the loop's high ground is inside, behind every rock (%d of %d)" % [inward, loop.size() * 7])
		if trace:
			for kind in worst:
				check(worst[kind][0] < 0.05, "%s: no groove in front of the rock (%.2f tiles)" % [kind, worst[kind][0]])
				check(worst[kind][1] < 0.15, "%s: the ground 2 tiles out on the low ground (%.2f tiles)" % [kind, worst[kind][1]])
		else:
			check(most_groove > 0.3, "trace off: 0.1.7's groove as it was (%.2f)" % most_groove)


## Each piece's line: corners round the cell's corner, ends from a tile inside, where a point is from it.
func _line_test() -> void:
	var at := Vector2(10.0, 20.5)
	check(Heights.cliff_line(at, "west-to-east") == [0, at + Vector2(-2, 0), at + Vector2(2, 0)], "a straight piece edge to edge")
	check(Heights.cliff_line(at, "none-to-east") == [0, at + Vector2(-1, 0), at + Vector2(2, 0)], "a chain's start a tile in")
	check(Heights.cliff_line(at, "west-to-none") == [0, at + Vector2(-2, 0), at + Vector2(1, 0)], "a chain's end a tile in")
	check(Heights.cliff_line(at, "west-to-north") == [1, at + Vector2(-2, -2), at + Vector2(-2, 0), at + Vector2(0, -2)], "a corner round the cell's corner")
	check(Heights.cliff_line(at, "none-to-none").is_empty() and Heights.cliff_line(at, "bogus").is_empty(), "no line for the unknown")
	# west-to-north: the high ground's corner, inside the arc; west-to-south: a bay, the high ground outside.
	var outer := Heights.cliff_line(at, "west-to-north")
	var mid := at + Vector2(-2, -2) + Vector2(1, 1).normalized() * 2.0
	check(absf(Heights.line_offset(outer, mid).y) < 1e-4 and Heights.line_offset(outer, mid).x == 0.0, "on the arc: side 0")
	check(Heights.line_offset(outer, at + Vector2(-1.5, -1.5)).y > 0.0 and Heights.line_offset(outer, at).y < 0.0, "outer: high inside, low outside")
	var inner := Heights.cliff_line(at, "west-to-south")
	check(Heights.line_offset(inner, at + Vector2(-1.5, 1.5)).y < 0.0 and Heights.line_offset(inner, at).y > 0.0, "inner: low inside, high outside")
	var past := Heights.line_offset(outer, at + Vector2(-5.0, 0.5))
	check(is_equal_approx(past.x, 3.0) and is_equal_approx(past.y, 0.5) == false and absf(past.y - (-0.5)) < 1e-4,
		"past the start, carried on straight: %s" % str(past))


func _init() -> void:
	_line_test()
	_loop_test()
	_table(true, SEATED)
	_table(false, OLD)
	# A gap (one cliff blown up) still opens into a slope: in the gap the ground a tile out on the low
	# side is well up the slope, where beside the rock it is at the low ground.
	var g := Heights.new()
	g.origin = Vector2(-768.0, -768.0)
	g.cliff_height = 1.0
	g.trace = OS.get_environment("GAP_TRACE") != "0"
	var up := Main._high_side("west-to-east")
	for k in range(-12, 13):
		if k != 0:
			g.cliffs.append([Vector2(4.0 * k, 0.5), up])
	var graise := PackedFloat32Array()
	graise.resize(Heights.SIZE * Heights.SIZE)
	var gnear := PackedFloat32Array()
	gnear.resize(Heights.SIZE * Heights.SIZE)
	g._cliffs(graise, gnear, Heights.SIZE, g.origin, g.cliffs)
	print("gap profile: ", [-1.0, 0.0, 1.0, 2.0, 3.0].map(func(o): return snappedf(_sample(g, graise, Vector2(0.0, 0.5 + o)), 0.01)))
	print("rock profile: ", [-1.0, 0.0, 1.0, 2.0, 3.0].map(func(o): return snappedf(_sample(g, graise, Vector2(-8.0, 0.5 + o)), 0.01)))
	var in_gap := _sample(g, graise, Vector2(0.0, 1.5))
	var by_rock := _sample(g, graise, Vector2(-8.0, 1.5))
	check(in_gap > 0.15 and by_rock < 0.02, "a gap opens into a slope: %.2f in the gap, %.2f beside the rock" % [in_gap, by_rock])
	# The image: three channels only when asked for; two as before.
	var j := Heights.new()
	j.origin = Vector2(-768.0, -768.0)
	j.cliff_height = 2.0
	j.detail = 0.0
	j.cliffs = [[Vector2(0.0, 0.5), Main._high_side("west-to-east")]]
	j.run()
	check(j.image.get_format() == Image.FORMAT_RGF, "two channels by default (an older Zenith)")
	var j3 := Heights.new()
	j3.origin = j.origin
	j3.cliff_height = 2.0
	j3.detail = 0.0
	j3.cliffs = j.cliffs
	j3.channels = 3
	j3.run()
	check(j3.image.get_format() == Image.FORMAT_RGBF, "three channels when Zenith reads them")
	var i := int((0.0 - j3.origin.x) / Heights.STEP)
	var k := int((1.0 - j3.origin.y) / Heights.STEP)
	var px := j3.image.get_pixel(i, k)
	var p2 := j.image.get_pixel(i, k)
	check(is_equal_approx(px.r, p2.r) and is_equal_approx(px.g, p2.g) and px.b > 0.5,
		"the third channel beside the same red and green: %s / %s" % [str(px), str(p2)])
	var j4 := Heights.new()
	j4.origin = j.origin
	j4.cliff_height = 2.0
	j4.detail = 0.0
	j4.cliffs = j.cliffs
	j4.channels = 3
	j4.near_cliffs = false
	j4.run()
	check(j4.image.get_pixel(i, k).b == 0.0, "Bare ground by cliffs off: blue 0")
	_patch_test()
	_cache_test()
	print("heights_test: %s" % ("PASS" if fails == 0 else "FAILS %d" % fails))
	quit(1 if fails else 0)


## Quick building updates (0.1.9): a patch over the last field gives what working it all out gives,
## to the last bit, and a patch that changes no height sends nothing.
func _patch_test() -> void:
	var pads := [[Vector2(10.0, 12.0), Vector2(1.5, 1.5)], [Vector2(40.0, -30.0), Vector2(0.5, 0.5)],
		[Vector2(13.0, 12.0), Vector2(1.5, 1.5)]]
	var a := Heights.new()
	a.origin = Vector2(-768.0, -768.0)
	a.channels = 3
	a.pads = pads.duplicate()
	a.run()
	var more := pads.duplicate()
	more.append([Vector2(16.0, 13.0), Vector2(2.5, 2.5)])
	var b := Heights.new()
	b.origin = a.origin
	b.channels = 3
	b.pads = more
	b.layers = a.layers
	b.patch_rects = [Rect2(Vector2(0.0, 0.0), Vector2(32.0, 32.0)).grow(10.5)]
	b.run()
	var whole := Heights.new()
	whole.origin = a.origin
	whole.channels = 3
	whole.pads = more
	whole.run()
	check(b.patched > 0 and b.image != null and b.image.get_data() == whole.image.get_data(),
		"a patch is the whole field's heights: %d texels, %s" % [b.patched, ", ".join(b.redone)])
	var c := Heights.new()
	c.origin = a.origin
	c.channels = 3
	c.pads = more
	c.layers = b.layers
	c.patch_rects = [Rect2(Vector2(-64.0, -64.0), Vector2(32.0, 32.0))]
	c.run()
	check(c.unchanged and c.image == null, "a patch that changes nothing sends nothing")


## Kept fields (0.1.10): a field written to disk and read back shows the same image, and a field made
## from its stages with the same inputs redoes nothing but the buildings and has the same key and image;
## other settings aren't read back, and a copy without output keeps a later job from changing it.
func _cache_test() -> void:
	var dir := OS.get_user_data_dir().path_join("te-cache-test")
	var cliffs := [[Vector2(0.0, 0.5), Main._high_side("west-to-east")], [Vector2(4.0, 0.5), Main._high_side("west-to-east")]]
	var pads := [[Vector2(30.0, 40.0), Vector2(1.5, 1.5)]]
	var a := Heights.new()
	a.origin = Vector2(-768.0, -768.0)
	a.channels = 3
	a.cliffs = cliffs
	a.cliffs_sig = PackedInt64Array([2, 11, 12])
	a.pads = pads
	a.pads_sig = PackedInt64Array([1, 5, 5])
	a.run()
	var settings := [1, 6.0, "same"]
	var path := FieldCache.file_for(dir.path_join("map"), a.origin)
	check(FieldCache.write(path, settings, a.origin, 3, a.field_key, a.layers.copy(true), dir, 1 << 30), "a field written")
	check(FieldCache.nearest(dir.path_join("map"), a.origin + Vector2(700.0, 800.0), 256.0) == path, "found near its middle")
	check(FieldCache.nearest(dir.path_join("map"), a.origin, 256.0) == "", "not found far from it")
	var got := FieldCache.read(path, settings)
	check(not got.is_empty() and got["image"].get_data() == a.image.get_data() and got["field_key"] == a.field_key,
		"read back: the same image and key")
	check(FieldCache.read(path, [1, 7.0, "same"]).is_empty(), "other settings: not read")
	var b := Heights.new()
	b.origin = a.origin
	b.channels = 3
	b.cliffs = cliffs
	b.cliffs_sig = a.cliffs_sig
	b.pads = pads
	b.pads_sig = a.pads_sig
	b.layers = got.get("layers")
	b.run()
	check(Array(b.redone) == ["buildings"] and b.field_key == a.field_key and b.image.get_data() == a.image.get_data(),
		"from the kept stages only the buildings are redone, the same field: %s" % ", ".join(b.redone))
	var kept := a.layers.copy(false)
	var before := kept.hills.duplicate()
	var c := Heights.new()
	c.origin = a.origin + Vector2(128.0, 0.0)
	c.layers = a.layers
	c.run()
	check(kept.hills == before and kept.out_data.is_empty(), "a kept copy isn't changed by the next field")
	# A small cap drops the oldest.
	FieldCache.prune(dir, 0)
	check(not FileAccess.file_exists(path), "past the cap the oldest go")
	DirAccess.remove_absolute(dir.path_join("map"))  # (empty folders, the test's own)
	DirAccess.remove_absolute(dir)
