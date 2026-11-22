extends SceneTree
## Checks scripts/heights.gd's cliff step against the table it was tuned to: where the ground stands
## across a straight cliff, as a share of the terrace, for each facing (Factorio's cliffs sit at even x
## and y + 0.5, the texel centres at odd tiles, so each facing has its own phase), with the step on the
## line (0.1.7) and the old one (`seat` off); and the third channel, how near a cliff.
## Run with any Godot 4.4+ project (no add-on API needed), e.g. from Zenith's client folder:
##   godot --headless --path client -s <this add-on>/tests/heights_test.gd

const Heights := preload("../scripts/heights.gd")
const Main := preload("../main.gd")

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
	j._cliffs(raise, near)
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


func _init() -> void:
	_table(true, SEATED)
	_table(false, OLD)
	# A gap (one cliff blown up) still opens into a slope: in the gap the ground a tile out on the low
	# side is well up the slope, where beside the rock it is at the low ground.
	var g := Heights.new()
	g.origin = Vector2(-768.0, -768.0)
	g.cliff_height = 1.0
	var up := Main._high_side("west-to-east")
	for k in range(-12, 13):
		if k != 0:
			g.cliffs.append([Vector2(4.0 * k, 0.5), up])
	var graise := PackedFloat32Array()
	graise.resize(Heights.SIZE * Heights.SIZE)
	var gnear := PackedFloat32Array()
	gnear.resize(Heights.SIZE * Heights.SIZE)
	g._cliffs(graise, gnear)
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
	print("heights_test: %s" % ("PASS" if fails == 0 else "FAILS %d" % fails))
	quit(1 if fails else 0)
