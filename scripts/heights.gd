extends RefCounted
## One height field, worked out on a worker thread from what the main thread gathered (main.gd):
## the hills' noise, flat ground along water, and steps up at Factorio's cliffs. Nothing here
## touches the scene or the API; `run()` fills `image`.
##
## The field is a square grid of SIZE x SIZE texels, STEP tiles each, its first texel's corner at
## `origin` (world x east, z south). Heights are in tiles.
##
## How a height is made, at each texel's centre:
##   hills   fractal noise over the map (`hill_size` tiles across), 0 to `height` tiles; small
##           bumps (`detail`) on top
##   cliffs  terraces: near the cliffs each texel blends the cliffs round it (which side of each
##           it is on, weighted by how near), so a chain of cliff pieces turning corners makes one
##           smooth edge; further out that is carried on from the nearest ground near a cliff and
##           smoothed, so a ring of cliffs stands up as a plateau and the high side of a line
##           stays high. The step rises across the cliff's line, from CLIFF_STEP_FROM to
##           CLIFF_STEP_TO tiles (a hard step, within one texel either side of the line), so the
##           rock's whole face stands clear of the ground on the low side and the high ground runs
##           level up to its crest; Zenith seats the rock in it (on the low ground, grown with a
##           terrace taller than its own height, never under the high ground). `seat` off: the step
##           under the rock's front as before 0.1.7 (CLIFF_STEP_OLD_FROM to _TO), which buried
##           the face of a south-facing cliff to its column tops.
##           Past the end of a line the raise ramps back down (Factorio's gaps in a chain).
##           `trace` (0.1.8): the step follows each cliff's own line (cliff_line: the corners' quarter
##           circles, a chain's end a tile into its cell), a cliff decides only beside its own run (or
##           in a gap), and one further away than the nearest counts for less: before, the cliffs
##           round a turning chain lifted the ground a few tiles in front of a rock (a groove at its
##           foot) and a corner's step stood up to 1.4 tiles off its rock.
##   water   everything eased down to 0 within `shore` tiles of water (or a platform's void), so
##           lakes and the sea stay at their level with the ground sloping down to them
##   edges   faded to 0 over the grid's last EDGE texels: past the grid the ground is flat
##
## The image has two channels: red the ground's height, green the same without the cliffs'
## terraces, which Zenith lifts the cliff models by so the rock sits on the low ground; and with
## `channels` 3 (a Zenith that reads it: api.terrain.channels()) a third, blue, how near a cliff
## each texel is (0-1, `near_cliffs`: TINT_NEAR tiles from the rock and fading out to
## TINT_LOW_REACH on the low side, TINT_HIGH_REACH on the high), where Zenith tints the ground
## to bare rock and dirt, as Factorio's cliffs' scree lies at their foot.
##
## Each stage's result is kept (`layers`, which main.gd hands from one field to the next) with
## what it was worked out from, and a stage whose inputs are as they were isn't worked out again:
## a building placed only levels the pads again (tens of milliseconds where the whole field takes
## 0.6-0.8 s), new water only redoes the shores, and only moving the grid or a hills setting redoes
## the noise. The result is the same as working everything out afresh.

const SIZE := 768
const STEP := 2.0  # tiles a texel: 1,536 tiles of map; fine enough for a cliff's step to stay sharp
const EDGE := 48  # texels faded to flat at the grid's border
const CLIFF_REACH := 96.0  # tiles from a cliff its terrace reaches before fading back
const CLIFF_NEAR := 24.0  # tiles round a cliff in which the cliffs are blended
const CLIFF_END_RAMP := 16.0  # tiles past a line's end over which its raise ramps back down
const CLIFF_STEP_FROM := -0.2  # tiles across the line (negative: the low side) where the step starts
const CLIFF_STEP_TO := 0.2  # and where it is at full height, on the high side: a hard step on the line
const CLIFF_STEP_OLD_FROM := -1.2  # `seat` off, as before 0.1.7: the step under the rock, behind its front
const CLIFF_STEP_OLD_TO := -0.2
const TINT_NEAR := 1.5  # tiles from a cliff's run within which the ground is fully tinted
const TINT_LOW_REACH := 6.0  # tiles out on the low side where the tint has faded out (the scree's apron)
const TINT_HIGH_REACH := 3.5  # and on the high side (the crest's stones)
const CLIFF_BLUR := 6  # texels: how far the plateau beyond the cliffs is smoothed
## Past a cliff's run (the gap a cliff explosive left, or a chain's end) the step softens into a
## slope this many tiles wide, over GAP_SOFTEN tiles.
const GAP_SLOPE := 10.0
const GAP_SOFTEN := 6.0
## `trace`: a cliff further from a texel than the nearest one counts for less, by this much a tile
## further (e^-x): another cliff's side doesn't reach through the nearest cliff's line into its ground.
const CLIFF_NEAREST_FALLOFF := 0.5
const PAD_MARGIN := 4.0  # tiles round a levelled building over which the ground blends back
const CHUNK := 32

# In:
var origin := Vector2.ZERO
var noise_seed := 0
var height := 6.0
var hill_size := 192.0
var detail := 1.0
var shore := 28.0
var cliff_height := 2.5
var seat := true  # the hard step on the line (CLIFF_STEP_*); false: CLIFF_STEP_OLD_* as before 0.1.7
## The step along each cliff's own line (cliff_line: a corner's quarter circle, a chain end's short run), and
## each cliff deciding the ground's side only beside its own run (or past every run: a gap, a chain's end).
## False: as 0.1.7, every cliff a straight 4-tile run through its position whose side reached 24 tiles past its
## ends, so the corners round a cliff's run lifted the ground a few tiles out in front of it (a groove at the
## rock's foot) and a corner's step stood up to 1.4 tiles off its rock.
var trace := true
var near_cliffs := true  # blue: how near a cliff (with `channels` 3)
var channels := 2  # 3: red, green and blue (a Zenith with api.terrain.channels() 3); 2: red and green
## Vector2i chunk -> PackedByteArray of its 32 x 32 tile kinds (0 land, 1 water, 2 void), only for
## chunks with water or void (land needs nothing).
var wet_chunks := {}
## [[Vector2 position, Vector2 high side (unit), String orientation (optional: without it a straight run
## through the position)], ...]
var cliffs: Array = []
## Buildings the ground is levelled under: [[Vector2 position, Vector2 half size], ...]
var pads: Array = []
## What the cliffs and the water are, whatever their order (main.gd's signatures): a layer is
## worked out again when its own changed.
var cliffs_sig := PackedInt64Array()
var wet_sig := PackedInt64Array()
## The last field's layers (null: none yet). Owned by this job while it runs.
var layers: Layers
## World rects (tiles) where only buildings changed since the last field (main.gd, "Quick building
## updates"): with everything else as the last field had it, only the pads inside them are worked
## out again, over the last field's output (empty: the whole field, as before).
var patch_rects: Array = []
## Zenith's TerrainFieldNative (api.terrain.native(), "Fast native maths"), or null: the hills, cliffs,
## water, ground, pads and the image's floats worked out in its C++, to the same floats as the GDScript
## here (which stays the path without it, and what the tests check against).
var native = null

# Out:
var image: Image
var millis := 0
## The lowest and highest height in the field (0 included): pads only even out heights already
## there, so the layers' range holds for every field made from them.
var lift := Vector2.ZERO
## The stages worked out for this field ("hills", "cliffs", "water", "ground", "buildings").
var redone := PackedStringArray()
## A patch (patch_rects) that left every height as it was: `image` is null, nothing to send.
var unchanged := false
## Texels a patch worked out again (0: the whole field).
var patched := 0
## The buildings' signature (main.gd's, whatever their order), beside out_key in field_key.
var pads_sig := PackedInt64Array()
## What the field was made from, all of it (set by run()): two fields with the same key are the same,
## so main.gd doesn't send a field again that Zenith already shows (one kept on disk, 0.1.10).
var field_key: Array = []


## A field's stages, kept with what each was worked out from.
class Layers:
	extends RefCounted
	var hills_key: Array = []
	var hills := PackedFloat32Array()  # the noise
	var cliffs_key: Array = []
	var raise := PackedFloat32Array()  # the cliffs' terraces (zeros without cliffs)
	var near := PackedFloat32Array()  # how near a cliff, 0-1 (zeros without cliffs)
	var water_key: Array = []
	var water := PackedFloat32Array()  # texels to the nearest water (empty: none in the grid)
	var base_key: Array = []
	var ground := PackedFloat32Array()  # the hills after the shores and edges (green, before the pads)
	var full := PackedFloat32Array()  # ground + raise (red, before the pads)
	var lift := Vector2.ZERO  # lowest and highest of ground and full
	# The last field's output, for a patch (patch_rects) to build on: red and green after the pads,
	# the image's floats, and what they were made from (out_key; empty: none kept).
	var out_key: Array = []
	var out_full := PackedFloat32Array()
	var out_ground := PackedFloat32Array()
	var out_data := PackedFloat32Array()

	## A copy sharing the arrays (run() only ever puts new arrays in, never writes into kept ones), so
	## another field's job can't change it: `with_out` false leaves the output out (about half the
	## memory; a field made from it builds its output again).
	func copy(with_out := true) -> Layers:
		var c := Layers.new()
		c.hills_key = hills_key
		c.hills = hills
		c.cliffs_key = cliffs_key
		c.raise = raise
		c.near = near
		c.water_key = water_key
		c.water = water
		c.base_key = base_key
		c.ground = ground
		c.full = full
		c.lift = lift
		if with_out:
			c.out_key = out_key
			c.out_full = out_full
			c.out_ground = out_ground
			c.out_data = out_data
		return c


func run() -> void:
	var t0 := Time.get_ticks_msec()
	var n := SIZE * SIZE
	if layers == null:
		layers = Layers.new()
	var l := layers
	var hills_key := [origin, noise_seed, height, hill_size, detail]
	if l.hills_key != hills_key or l.hills.size() != n:
		var moved: bool = l.hills.size() == n and l.hills_key.size() == 5 and l.hills_key.slice(1) == hills_key.slice(1)
		if moved and _hills_moved(l, l.hills_key[0]):
			redone.append("hills (moved)")
		else:
			l.hills = PackedFloat32Array()
			l.hills.resize(n)
			l.hills = _hills_into(l.hills, 0, SIZE, 0, SIZE)
			redone.append("hills")
		l.hills_key = hills_key
	var with_cliffs := cliff_height > 0.0 and not cliffs.is_empty()
	var cliffs_key := [origin, cliff_height, cliffs_sig, seat, trace] if with_cliffs else []
	if l.cliffs_key != cliffs_key or l.raise.size() != n:
		l.raise = PackedFloat32Array()
		l.raise.resize(n)
		l.near = PackedFloat32Array()
		l.near.resize(n)
		if with_cliffs:
			if native != null:
				var rn: Array = native.cliffs(SIZE, origin, STEP, _cliff_floats(), seat, trace, cliff_height)
				l.raise = rn[0]
				l.near = rn[1]
			else:
				_cliffs(l.raise, l.near)
			redone.append("cliffs")
		l.cliffs_key = cliffs_key
	var with_water := shore > 0.0 and not wet_chunks.is_empty()
	var water_key := [origin, wet_sig] if with_water else []
	if with_water and l.water_key != water_key:
		l.water = native.water_distance(SIZE, origin, STEP, wet_chunks) if native != null else _water_distance()
		l.water_key = water_key
		redone.append("water")
	var base_key := [hills_key, cliffs_key, water_key, shore if with_water else 0.0]
	if native != null and (l.base_key != base_key or l.full.size() != n):
		var b: Array = native.base(l.hills, l.raise, l.water if with_water else PackedFloat32Array(), SIZE, STEP,
			shore, EDGE, with_cliffs)
		l.ground = b[0]
		l.full = b[1]
		l.lift = b[2]
		l.base_key = base_key
		redone.append("ground")
	if l.base_key != base_key or l.full.size() != n:
		var h := l.hills.duplicate()
		var r := l.raise.duplicate()
		if with_water and not l.water.is_empty():
			_apply_shores(h, r, l.water)
		_edges(h, r)
		var sum := h  # no cliffs: the ground as it is (never changed in place: pads take copies)
		if with_cliffs:
			sum = PackedFloat32Array()
			sum.resize(n)
			for idx in n:
				sum[idx] = h[idx] + r[idx]
		l.ground = h
		l.full = sum
		l.lift = _range_of(h, sum) if with_cliffs else _range_of(h, PackedFloat32Array())
		l.base_key = base_key
		redone.append("ground")
	var out_key := [base_key, channels, near_cliffs]
	if not patch_rects.is_empty() and redone.is_empty() and l.out_key == out_key and l.out_data.size() == n * channels:
		lift = l.lift
		_patch(l)
		field_key = [l.out_key, pads_sig]
		millis = Time.get_ticks_msec() - t0
		return
	var full := l.full
	var h := l.ground
	if not pads.is_empty():
		if native != null:
			var pairs := _pad_pairs()
			full = native.pads(full, SIZE, origin, STEP, pairs, PAD_MARGIN)
			h = native.pads(h, SIZE, origin, STEP, pairs, PAD_MARGIN)
		else:
			full = full.duplicate()
			h = h.duplicate()
			_pads(full)
			_pads(h)
		redone.append("buildings")
	lift = l.lift
	if native != null:
		var tint_n := l.near if channels >= 3 and near_cliffs and l.near.size() == n else PackedFloat32Array()
		var data: PackedFloat32Array = native.interleave(full, h, tint_n, channels)
		image = Image.create_from_data(SIZE, SIZE, false, Image.FORMAT_RGBF if channels >= 3 else Image.FORMAT_RGF, data.to_byte_array())
		_keep_out(l, out_key, full, h, data)
	elif channels >= 3:
		var tint := l.near if near_cliffs and l.near.size() == n else PackedFloat32Array()
		var rgb := PackedFloat32Array()
		rgb.resize(n * 3)
		for idx in n:
			rgb[idx * 3] = full[idx]
			rgb[idx * 3 + 1] = h[idx]
			if not tint.is_empty():
				rgb[idx * 3 + 2] = tint[idx]
		image = Image.create_from_data(SIZE, SIZE, false, Image.FORMAT_RGBF, rgb.to_byte_array())
		_keep_out(l, out_key, full, h, rgb)
	else:
		var rg := PackedFloat32Array()
		rg.resize(n * 2)
		for idx in n:
			rg[idx * 2] = full[idx]
			rg[idx * 2 + 1] = h[idx]
		image = Image.create_from_data(SIZE, SIZE, false, Image.FORMAT_RGF, rg.to_byte_array())
		_keep_out(l, out_key, full, h, rg)
	field_key = [out_key, pads_sig]
	millis = Time.get_ticks_msec() - t0


## World x, z of texel (i, j)'s centre.
func _centre(i: int, j: int) -> Vector2:
	return origin + Vector2(i + 0.5, j + 0.5) * STEP


## The hills' noise for texels i0..i1-1 of rows j0..j1-1 (into `h`, a whole field's array).
func _hills_rows(h: PackedFloat32Array, i0: int, i1: int, j0: int, j1: int) -> void:
	var big := FastNoiseLite.new()
	big.noise_type = FastNoiseLite.TYPE_PERLIN
	big.seed = noise_seed
	big.frequency = 1.0 / maxf(hill_size, 8.0)
	big.fractal_type = FastNoiseLite.FRACTAL_FBM
	big.fractal_octaves = 3
	big.fractal_gain = 0.45
	var small := FastNoiseLite.new()
	small.noise_type = FastNoiseLite.TYPE_PERLIN
	small.seed = noise_seed + 7919
	small.frequency = 1.0 / 22.0
	small.fractal_type = FastNoiseLite.FRACTAL_NONE
	var bumps := detail * 0.15 * height
	for j in range(j0, j1):
		var row := j * SIZE
		for i in range(i0, i1):
			var p := _centre(i, j)
			# Perlin fBm sits mostly within -0.6..0.6: spread to 0..1, then a little flatter
			# in the valleys so there are open plains between the hills.
			var b := clampf(big.get_noise_2d(p.x, p.y) * 0.85 + 0.5, 0.0, 1.0)
			var v := height * b * b * (3.0 - 2.0 * b)
			if bumps > 0.0:
				v += bumps * small.get_noise_2d(p.x, p.y)
			h[row + i] = v


## _hills_rows, in the native code when there is one; the array with them in (a new one from the native).
func _hills_into(h: PackedFloat32Array, i0: int, i1: int, j0: int, j1: int) -> PackedFloat32Array:
	if native == null:
		_hills_rows(h, i0, i1, j0, j1)
		return h
	return native.hills(h, SIZE, origin, STEP, noise_seed, height, hill_size, detail, i0, i1, j0, j1)


## The cliffs for the native code (TerrainFieldNative.cliffs): 11 floats each, its position, its high
## side, its line's kind (cliff_line's, or a straight 4-tile run through its position as _cliffs takes
## it) and points.
func _cliff_floats() -> PackedFloat32Array:
	var f := PackedFloat32Array()
	f.resize(cliffs.size() * 11)
	for k in cliffs.size():
		var c: Array = cliffs[k]
		var at: Vector2 = c[0]
		var up: Vector2 = c[1]
		var o := k * 11
		f[o] = at.x
		f[o + 1] = at.y
		f[o + 2] = up.x
		f[o + 3] = up.y
		if not trace:
			continue
		var line: Array = cliff_line(at, str(c[2])) if c.size() > 2 else []
		if line.is_empty():
			var run0 := Vector2(-up.y, up.x)
			line = [0, at - run0 * 2.0, at + run0 * 2.0]
		f[o + 4] = float(line[0])
		for p in line.size() - 1:
			var v: Vector2 = line[p + 1]
			f[o + 5 + p * 2] = v.x
			f[o + 6 + p * 2] = v.y
	return f


## The buildings for the native code (TerrainFieldNative.pads): each one's position, then its half size.
func _pad_pairs() -> PackedVector2Array:
	var v := PackedVector2Array()
	v.resize(pads.size() * 2)
	for k in pads.size():
		v[k * 2] = pads[k][0]
		v[k * 2 + 1] = pads[k][1]
	return v


## The field moved (its corner from `old_origin` to `origin`, whole texels apart), the hills'
## settings the same: the noise is the map's, so where the two squares overlap it is copied
## across and only the strips that came into view are worked out (a field moved 256 tiles works
## out a third of its texels, not all). The same values to the last bit as working it all out.
## False when the squares don't overlap or aren't a whole number of texels apart.
func _hills_moved(l: Layers, old_origin: Vector2) -> bool:
	var shift := (origin - old_origin) / STEP
	var dx := int(round(shift.x))
	var dy := int(round(shift.y))
	if not is_equal_approx(shift.x, float(dx)) or not is_equal_approx(shift.y, float(dy)):
		return false
	if absi(dx) >= SIZE or absi(dy) >= SIZE:
		return false
	var old := l.hills
	var h := PackedFloat32Array()
	h.resize(SIZE * SIZE)
	# New texel (i, j) is old texel (i + dx, j + dy).
	var i0 := maxi(0, -dx)  # the columns the old field has
	var i1 := mini(SIZE, SIZE - dx)
	for j in SIZE:
		var oj := j + dy
		if oj < 0 or oj >= SIZE:
			continue
		var row := j * SIZE
		var orow := oj * SIZE
		for i in range(i0, i1):
			h[row + i] = old[orow + i + dx]
	var j0 := maxi(0, -dy)  # the rows the old field has
	var j1 := mini(SIZE, SIZE - dy)
	# Whole new rows above and below the old square, then the new columns beside it.
	h = _hills_into(h, 0, SIZE, 0, j0)
	h = _hills_into(h, 0, SIZE, j1, SIZE)
	if i0 > 0:
		h = _hills_into(h, 0, i0, j0, j1)
	if i1 < SIZE:
		h = _hills_into(h, i1, SIZE, j0, j1)
	l.hills = h
	return true


## A cliff's own line, as Zenith's rock follows it (its tools/models/nature/cliffs.py): from the middle
## of the cell's edge it comes in by to the middle of the edge it leaves by (x east, y south, the cell
## 4 tiles square round `at`): straight across; a quarter circle of radius 2 round the corner between
## two edges that meet; a chain's end from a tile inside the cell ("none": the rock tapers off there).
## [0, start, end] for a straight run, [1, corner, start, end] for a quarter circle; the high ground on
## the left going from start to end. Empty for an orientation it doesn't know.
static func cliff_line(at: Vector2, orientation: String) -> Array:
	var parts := orientation.split("-to-")
	if parts.size() != 2:
		return []
	var a := _edge_of(parts[0])
	var b := _edge_of(parts[1])
	if a == Vector2.INF or b == Vector2.INF or (a == Vector2.ZERO and b == Vector2.ZERO) or a == b:
		return []
	if a == Vector2.ZERO:
		return [0, at - b * 0.5, at + b]
	if b == Vector2.ZERO:
		return [0, at + a, at - a * 0.5]
	if a == -b:
		return [0, at + a, at + b]
	return [1, at + a + b, at + a, at + b]


static func _edge_of(name: String) -> Vector2:
	match name:
		"west": return Vector2(-2.0, 0.0)
		"east": return Vector2(2.0, 0.0)
		"north": return Vector2(0.0, -2.0)
		"south": return Vector2(0.0, 2.0)
		"none": return Vector2.ZERO
	return Vector2.INF


## Where point `p` is from a cliff's line (cliff_line): x how far past the line's ends (0 beside it),
## y which side (tiles, + the high side): across a straight run its distance from the line; round a
## quarter circle the distance from the circle; past an end, carried on straight from that end.
static func line_offset(line: Array, p: Vector2) -> Vector2:
	if int(line[0]) == 0:
		var p0: Vector2 = line[1]
		var p1: Vector2 = line[2]
		var len := p0.distance_to(p1)
		var dir := (p1 - p0) / len
		var t := (p - p0).dot(dir)
		return Vector2(maxf(maxf(-t, t - len), 0.0), (p - p0).dot(Vector2(dir.y, -dir.x)))
	var c: Vector2 = line[1]
	var e0: Vector2 = line[2]
	var e1: Vector2 = line[3]
	var d0 := (e0 - c) * 0.5
	var d1 := (e1 - c) * 0.5
	var v := p - c
	var a0 := v.dot(d0)
	var a1 := v.dot(d1)
	# Going from e0 the heading is d1, at e1 it is -d0; the high side on the left of it.
	var up0 := Vector2(d1.y, -d1.x)
	if a0 >= 0.0 and a1 >= 0.0:
		var r := v.length()
		return Vector2(0.0, (r - 2.0) if up0.dot(d0) > 0.0 else (2.0 - r))
	var past0 := -a1  # past the start (towards -d1)
	var past1 := -a0  # past the end (towards -d0)
	if a1 < 0.0 and (a0 >= 0.0 or past0 <= past1):
		return Vector2(past0, (p - e0).dot(up0))
	var up1 := Vector2(-d0.y, d0.x)
	return Vector2(past1, (p - e1).dot(up1))


## Terraces from the cliffs into `raise`. Near the cliffs (CLIFF_NEAR): every cliff splats which
## side of it each texel is on (0 low, 1 high, the step behind the rock), weighted by nearness, so
## the pieces of a chain blend into one edge. Beyond: each texel takes the blended value of the
## nearest texel near a cliff (a two-pass chamfer carrying it), box-blurred so the plateau's far
## edges are soft, faded out by CLIFF_REACH. Into `near` how near a cliff each texel is (0-1, see
## the top): the most of any cliff's, faded where a line ends as its raise is.
func _cliffs(raise: PackedFloat32Array, near_out: PackedFloat32Array) -> void:
	var n := SIZE * SIZE
	var wsum := PackedFloat32Array()
	wsum.resize(n)
	var ssum := PackedFloat32Array()
	ssum.resize(n)
	var near := PackedFloat32Array()  # tiles to the nearest cliff, in the near band
	near.resize(n)
	near.fill(1.0e9)
	# How much the texel lies beside a cliff's run rather than past a line's end: the most of any
	# cliff near it, so pieces in a chain cover each other's ends and only a real end ramps down.
	var cover := PackedFloat32Array()
	cover.resize(n)
	var rad := int(ceil(CLIFF_NEAR / STEP))
	var step_from := CLIFF_STEP_FROM if seat else CLIFF_STEP_OLD_FROM
	var step_to := CLIFF_STEP_TO if seat else CLIFF_STEP_OLD_TO
	# `seat`: how much each texel lies beside some cliff's run (1) rather than past every run (0). A
	# cliff's step opens into a slope past its own run only where no other cliff's run covers the
	# texel: inside a chain each piece's neighbours no longer soften its step (before 0.1.7 they
	# did, leaving a third of the terrace on the line and a tenth at the rock's foot).
	var inside := PackedFloat32Array()
	# `trace`: each cliff's own line (cliff_line), else a straight 4-tile run through its position.
	var lines: Array = []
	if trace:
		for c in cliffs:
			var line: Array = cliff_line(c[0], str(c[2])) if c.size() > 2 else []
			if line.is_empty():
				var at0: Vector2 = c[0]
				var run0 := Vector2(-c[1].y, c[1].x)
				line = [0, at0 - run0 * 2.0, at0 + run0 * 2.0]
			lines.append(line)
	var nearest := PackedFloat32Array()  # `trace`: tiles to the nearest cliff's run
	var offsets: Array = []  # `trace`: each cliff's line_offset over its window, row by row (read twice)
	if trace:
		nearest.resize(n)
		nearest.fill(1.0e9)
	if seat or trace:
		inside.resize(n)
		for ck in cliffs.size():
			var c: Array = cliffs[ck]
			var at: Vector2 = c[0]
			var up: Vector2 = c[1]
			var run := Vector2(-up.y, up.x)
			var ci := int(floor((at.x - origin.x) / STEP))
			var cj := int(floor((at.y - origin.y) / STEP))
			var offs := PackedVector2Array()
			if trace:
				offsets.append(offs)
			if ci < -rad or cj < -rad or ci >= SIZE + rad or cj >= SIZE + rad:
				continue
			for j2 in range(maxi(cj - rad, 0), mini(cj + rad + 1, SIZE)):
				for i2 in range(maxi(ci - rad, 0), mini(ci + rad + 1, SIZE)):
					var rel := _centre(i2, j2) - at
					# Within a run (a 4-tile segment), easing out over a tile past its end, so a gap (a
					# blown-up cliff) still opens fully a tile in.
					var ins := 0.0
					var idx := j2 * SIZE + i2
					if trace:
						var off := line_offset(lines[ck], _centre(i2, j2))
						offs.append(off)
						if absf(off.y) <= CLIFF_NEAR:
							ins = 1.0 - clampf(off.x, 0.0, 1.0)
						var dd0 := off.length()
						if dd0 < nearest[idx]:
							nearest[idx] = dd0
					else:
						ins = 1.0 - clampf(absf(rel.dot(run)) - 2.0, 0.0, 1.0)
					if ins > inside[idx]:
						inside[idx] = ins
	for ck in cliffs.size():
		var c: Array = cliffs[ck]
		var at: Vector2 = c[0]
		var up: Vector2 = c[1]
		var run := Vector2(-up.y, up.x)
		var ci := int(floor((at.x - origin.x) / STEP))
		var cj := int(floor((at.y - origin.y) / STEP))
		if ci < -rad or cj < -rad or ci >= SIZE + rad or cj >= SIZE + rad:
			continue
		var offs: PackedVector2Array = offsets[ck] if trace else PackedVector2Array()
		var at_off := 0
		for j2 in range(maxi(cj - rad, 0), mini(cj + rad + 1, SIZE)):
			for i2 in range(maxi(ci - rad, 0), mini(ci + rad + 1, SIZE)):
				# Tiles past the cliff's run (0 beside it; along - 2 for a straight 4-tile run through its
				# position) and which side of its line.
				var past := 0.0
				var side := 0.0
				var along := 0.0
				if trace:
					var off := offs[at_off]
					at_off += 1
					past = off.x
					side = off.y
					along = past + 2.0
				else:
					var rel := _centre(i2, j2) - at
					along = absf(rel.dot(run))
					side = rel.dot(up)
				# Distance to the cliff's run (a 4-tile segment), not to its middle.
				var dd := Vector2(maxf(along - 2.0, 0.0), side).length()
				if dd > CLIFF_NEAR:
					continue
				# Sharp beside the rock; past its run (a gap where a cliff was blown up, or the end
				# of a chain) the step opens into a slope, so no bare wall is left standing.
				var open := clampf((along - 2.0) / GAP_SOFTEN, 0.0, 1.0)
				var idx := j2 * SIZE + i2
				if seat or trace:
					open *= 1.0 - inside[idx]
				var widen := open * GAP_SLOPE * 0.5
				var k := smoothstep(step_from - widen, step_to + widen, side)
				var w := 1.0 / (1.0 + dd * dd * 0.25)
				if trace:
					# Only beside its own run, or where the texel is beside no run at all (a gap, past a
					# chain's end): a cliff's side reached on past its ends into its neighbours' ground.
					w *= maxf(1.0 - clampf(past, 0.0, 1.0), 1.0 - inside[idx])
					# (Not in a gap, beside no run: there the cliffs round it make the slope together.)
					w *= exp(-(dd - nearest[idx]) * CLIFF_NEAREST_FALLOFF * inside[idx])
				wsum[idx] += w
				ssum[idx] += w * k
				var cv := 1.0 - smoothstep(0.0, CLIFF_END_RAMP, along - 2.0)
				if cv > cover[idx]:
					cover[idx] = cv
				var reach := TINT_HIGH_REACH if side > 0.0 else TINT_LOW_REACH
				var tint := (1.0 - smoothstep(TINT_NEAR, reach, dd)) * cv
				if tint > near_out[idx]:
					near_out[idx] = tint
				if dd < near[idx]:
					near[idx] = dd
	# The near band's blended side, carried outwards from the nearest band texel.
	var val := PackedFloat32Array()
	val.resize(n)
	var d := PackedFloat32Array()  # texels from the near band
	d.resize(n)
	d.fill(1.0e9)
	for idx in n:
		if wsum[idx] > 0.0:
			val[idx] = ssum[idx] / wsum[idx] * cover[idx]
			d[idx] = 0.0
	const A := 1.0
	const B := 1.4142
	for jj in SIZE:
		for ii in SIZE:
			var idx := jj * SIZE + ii
			if ii > 0 and d[idx - 1] + A < d[idx]:
				d[idx] = d[idx - 1] + A
				val[idx] = val[idx - 1]
			if jj > 0:
				if d[idx - SIZE] + A < d[idx]:
					d[idx] = d[idx - SIZE] + A
					val[idx] = val[idx - SIZE]
				if ii > 0 and d[idx - SIZE - 1] + B < d[idx]:
					d[idx] = d[idx - SIZE - 1] + B
					val[idx] = val[idx - SIZE - 1]
				if ii < SIZE - 1 and d[idx - SIZE + 1] + B < d[idx]:
					d[idx] = d[idx - SIZE + 1] + B
					val[idx] = val[idx - SIZE + 1]
	for jj in range(SIZE - 1, -1, -1):
		for ii in range(SIZE - 1, -1, -1):
			var idx := jj * SIZE + ii
			if ii < SIZE - 1 and d[idx + 1] + A < d[idx]:
				d[idx] = d[idx + 1] + A
				val[idx] = val[idx + 1]
			if jj < SIZE - 1:
				if d[idx + SIZE] + A < d[idx]:
					d[idx] = d[idx + SIZE] + A
					val[idx] = val[idx + SIZE]
				if ii < SIZE - 1 and d[idx + SIZE + 1] + B < d[idx]:
					d[idx] = d[idx + SIZE + 1] + B
					val[idx] = val[idx + SIZE + 1]
				if ii > 0 and d[idx + SIZE - 1] + B < d[idx]:
					d[idx] = d[idx + SIZE - 1] + B
					val[idx] = val[idx + SIZE - 1]
	var soft := _box_blur(val, CLIFF_BLUR)
	for idx in n:
		# Tiles to the nearest cliff: within the band its own, beyond it the band's edge and on.
		var tiles := near[idx] if d[idx] == 0.0 else CLIFF_NEAR + d[idx] * STEP
		if tiles > CLIFF_REACH:
			continue
		# Sharp near the cliffs, the smoothed plateau further out.
		var t := smoothstep(CLIFF_NEAR, CLIFF_NEAR * 2.0, tiles)
		var v := lerpf(val[idx], soft[idx], t)
		v *= 1.0 - smoothstep(CLIFF_REACH * 0.6, CLIFF_REACH, tiles)
		raise[idx] = cliff_height * v


## The output kept for the next patch (the arrays never changed in place after: a patch copies them).
static func _keep_out(l: Layers, key: Array, full: PackedFloat32Array, h: PackedFloat32Array, data: PackedFloat32Array) -> void:
	l.out_key = key
	l.out_full = full
	l.out_ground = h
	l.out_data = data


## Only the buildings in `patch_rects` changed: the field's 16-texel blocks those touch are worked
## out again over the last output, each from the ground before the pads and every pad reaching into
## it, in the pads' own order, so a patched texel is what working out the whole field gives, to the
## last bit. Nothing changed: `unchanged`, no image.
func _patch(l: Layers) -> void:
	const B := 16
	var blocks: int = SIZE / B
	var dirty := {}  # block index -> pads reaching into it
	for r in patch_rects:
		var rect: Rect2 = r
		var b0 := Vector2i(clampi(int(floor((rect.position.x - origin.x) / STEP)) / B, 0, blocks - 1),
			clampi(int(floor((rect.position.y - origin.y) / STEP)) / B, 0, blocks - 1))
		var b1 := Vector2i(clampi(int(floor((rect.end.x - origin.x) / STEP)) / B, 0, blocks - 1),
			clampi(int(floor((rect.end.y - origin.y) / STEP)) / B, 0, blocks - 1))
		if rect.end.x < origin.x or rect.end.y < origin.y or rect.position.x > origin.x + SIZE * STEP or rect.position.y > origin.y + SIZE * STEP:
			continue
		for by in range(b0.y, b1.y + 1):
			for bx in range(b0.x, b1.x + 1):
				if not dirty.has(by * blocks + bx):
					dirty[by * blocks + bx] = []
	if dirty.is_empty():
		unchanged = true
		return
	# Each pad into the dirty blocks it reaches.
	for k in pads.size():
		var at: Vector2 = pads[k][0]
		var reach: Vector2 = pads[k][1] + Vector2(PAD_MARGIN, PAD_MARGIN)
		var i0 := maxi(int(floor((at.x - reach.x - origin.x) / STEP)), 0)
		var i1 := mini(int(floor((at.x + reach.x - origin.x) / STEP)), SIZE - 1)
		var j0 := maxi(int(floor((at.y - reach.y - origin.y) / STEP)), 0)
		var j1 := mini(int(floor((at.y + reach.y - origin.y) / STEP)), SIZE - 1)
		if i1 < i0 or j1 < j0:
			continue
		for by in range(j0 / B, j1 / B + 1):
			for bx in range(i0 / B, i1 / B + 1):
				var key := by * blocks + bx
				if dirty.has(key):
					dirty[key].append(k)
	var full := l.out_full.duplicate()
	var h := l.out_ground.duplicate()
	var data := l.out_data.duplicate()
	var any := false
	for key in dirty:
		var win := Rect2i((key % blocks) * B, (key / blocks) * B, B, B)
		var list: Array = dirty[key]
		any = _pads_window(l.full, full, list, win) or any
		any = _pads_window(l.ground, h, list, win) or any
		patched += B * B
	if not any:
		unchanged = true
		return
	for key in dirty:  # (the blue, how near a cliff, is the pads' to keep)
		var bx: int = (key % blocks) * B
		var by: int = (key / blocks) * B
		for j in range(by, by + B):
			for i in range(bx, bx + B):
				var idx := j * SIZE + i
				data[idx * channels] = full[idx]
				data[idx * channels + 1] = h[idx]
	image = Image.create_from_data(SIZE, SIZE, false, Image.FORMAT_RGBF if channels >= 3 else Image.FORMAT_RGF, data.to_byte_array())
	_keep_out(l, l.out_key, full, h, data)
	redone.append("buildings (%d of %d blocks)" % [dirty.size(), blocks * blocks])


## _pads for the texels of `win` alone, from `base` (the ground before the pads) into `out`, with the
## pads `list` (indices into `pads`, in order): true when a texel's height changed.
func _pads_window(base: PackedFloat32Array, out: PackedFloat32Array, list: Array, win: Rect2i) -> bool:
	var w := win.size.x
	var wsum := PackedFloat32Array()
	wsum.resize(w * win.size.y)
	var hsum := PackedFloat32Array()
	hsum.resize(w * win.size.y)
	for k in list:
		var at: Vector2 = pads[k][0]
		var half: Vector2 = pads[k][1]
		var li := clampi(int(floor((at.x - origin.x) / STEP)), 0, SIZE - 1)
		var lj := clampi(int(floor((at.y - origin.y) / STEP)), 0, SIZE - 1)
		var level := base[lj * SIZE + li]
		var reach := half + Vector2(PAD_MARGIN, PAD_MARGIN)
		var i0 := maxi(int(floor((at.x - reach.x - origin.x) / STEP)), win.position.x)
		var i1 := mini(int(floor((at.x + reach.x - origin.x) / STEP)), win.end.x - 1)
		var j0 := maxi(int(floor((at.y - reach.y - origin.y) / STEP)), win.position.y)
		var j1 := mini(int(floor((at.y + reach.y - origin.y) / STEP)), win.end.y - 1)
		for j in range(j0, j1 + 1):
			for i in range(i0, i1 + 1):
				var c := _centre(i, j)
				var o := Vector2(maxf(absf(c.x - at.x) - half.x, 0.0), maxf(absf(c.y - at.y) - half.y, 0.0)).length()
				var wt := 1.0 - smoothstep(0.0, PAD_MARGIN, o)
				if wt <= 0.0:
					continue
				var li2 := (j - win.position.y) * w + (i - win.position.x)
				wsum[li2] += wt
				hsum[li2] += wt * level
	var changed := false
	for j in range(win.position.y, win.end.y):
		for i in range(win.position.x, win.end.x):
			var idx := j * SIZE + i
			var li2 := (j - win.position.y) * w + (i - win.position.x)
			var v := base[idx]
			var wt := wsum[li2]
			if wt > 0.0:
				v = lerpf(v, hsum[li2] / wt, minf(wt, 1.0))
			if v != out[idx]:
				out[idx] = v
				changed = true
	return changed


## Levels the ground under each building: its footprint at the height under its middle, blended
## back over PAD_MARGIN tiles round it; where buildings stand side by side their pads blend into
## one another (weighted by how much each covers a texel), so a row of machines shares a floor.
func _pads(f: PackedFloat32Array) -> void:
	var n := SIZE * SIZE
	var wsum := PackedFloat32Array()
	wsum.resize(n)
	var hsum := PackedFloat32Array()
	hsum.resize(n)
	var levels := PackedFloat32Array()
	levels.resize(pads.size())
	for k in pads.size():
		var at: Vector2 = pads[k][0]
		var i := clampi(int(floor((at.x - origin.x) / STEP)), 0, SIZE - 1)
		var j := clampi(int(floor((at.y - origin.y) / STEP)), 0, SIZE - 1)
		levels[k] = f[j * SIZE + i]
	for k in pads.size():
		var at: Vector2 = pads[k][0]
		var half: Vector2 = pads[k][1]
		var reach := half + Vector2(PAD_MARGIN, PAD_MARGIN)
		var i0 := maxi(int(floor((at.x - reach.x - origin.x) / STEP)), 0)
		var i1 := mini(int(floor((at.x + reach.x - origin.x) / STEP)), SIZE - 1)
		var j0 := maxi(int(floor((at.y - reach.y - origin.y) / STEP)), 0)
		var j1 := mini(int(floor((at.y + reach.y - origin.y) / STEP)), SIZE - 1)
		for j in range(j0, j1 + 1):
			for i in range(i0, i1 + 1):
				var c := _centre(i, j)
				var out := Vector2(maxf(absf(c.x - at.x) - half.x, 0.0), maxf(absf(c.y - at.y) - half.y, 0.0)).length()
				var w := 1.0 - smoothstep(0.0, PAD_MARGIN, out)
				if w <= 0.0:
					continue
				var idx := j * SIZE + i
				wsum[idx] += w
				hsum[idx] += w * levels[k]
	for idx in n:
		var w := wsum[idx]
		if w > 0.0:
			f[idx] = lerpf(f[idx], hsum[idx] / w, minf(w, 1.0))


## A separable box blur of `src` over `r` texels each way (running sums, clamped at the edges).
func _box_blur(src: PackedFloat32Array, r: int) -> PackedFloat32Array:
	var tmp := PackedFloat32Array()
	tmp.resize(src.size())
	var out := PackedFloat32Array()
	out.resize(src.size())
	var span := float(2 * r + 1)
	for jj in SIZE:
		var row := jj * SIZE
		var acc := 0.0
		for ii in range(-r, r + 1):
			acc += src[row + clampi(ii, 0, SIZE - 1)]
		for ii in SIZE:
			tmp[row + ii] = acc / span
			acc += src[row + mini(ii + r + 1, SIZE - 1)] - src[row + maxi(ii - r, 0)]
	for ii in SIZE:
		var acc := 0.0
		for jj in range(-r, r + 1):
			acc += tmp[clampi(jj, 0, SIZE - 1) * SIZE + ii]
		for jj in SIZE:
			out[jj * SIZE + ii] = acc / span
			acc += tmp[mini(jj + r + 1, SIZE - 1) * SIZE + ii] - tmp[maxi(jj - r, 0) * SIZE + ii]
	return out


## Distance to water in texels (a two-pass chamfer over the grid); empty when no water lies in it.
func _water_distance() -> PackedFloat32Array:
	var far := 1.0e9
	var d := PackedFloat32Array()
	d.resize(SIZE * SIZE)
	d.fill(far)
	var any := false
	for chunk in wet_chunks:
		var kinds: PackedByteArray = wet_chunks[chunk]
		var base := Vector2(chunk.x * CHUNK, chunk.y * CHUNK)
		for ty in CHUNK:
			for tx in CHUNK:
				if kinds[ty * CHUNK + tx] == 0:
					continue
				var i := int(floor((base.x + tx + 0.5 - origin.x) / STEP))
				var j := int(floor((base.y + ty + 0.5 - origin.y) / STEP))
				if i < 0 or j < 0 or i >= SIZE or j >= SIZE:
					continue
				d[j * SIZE + i] = 0.0
				any = true
	if not any:
		return PackedFloat32Array()
	const A := 1.0
	const B := 1.4142
	for j in SIZE:
		for i in SIZE:
			var idx := j * SIZE + i
			var v := d[idx]
			if i > 0:
				v = minf(v, d[idx - 1] + A)
			if j > 0:
				v = minf(v, d[idx - SIZE] + A)
				if i > 0:
					v = minf(v, d[idx - SIZE - 1] + B)
				if i < SIZE - 1:
					v = minf(v, d[idx - SIZE + 1] + B)
			d[idx] = v
	for j in range(SIZE - 1, -1, -1):
		for i in range(SIZE - 1, -1, -1):
			var idx := j * SIZE + i
			var v := d[idx]
			if i < SIZE - 1:
				v = minf(v, d[idx + 1] + A)
			if j < SIZE - 1:
				v = minf(v, d[idx + SIZE] + A)
				if i < SIZE - 1:
					v = minf(v, d[idx + SIZE + 1] + B)
				if i > 0:
					v = minf(v, d[idx + SIZE - 1] + B)
			d[idx] = v
	return d


## Everything eased down to 0 within `shore` tiles of the water (`d`: _water_distance).
func _apply_shores(h: PackedFloat32Array, r: PackedFloat32Array, d: PackedFloat32Array) -> void:
	# A water texel's centre may be on land a tile or two from the water: start the slope a texel
	# out so the bank meets the water at 0.
	for idx in d.size():
		var tiles := maxf(d[idx] - 1.0, 0.0) * STEP
		var k := smoothstep(0.0, shore, tiles)
		h[idx] *= k
		r[idx] *= k


## Lowest and highest of two layers, 0 included (as Zenith measures a field).
static func _range_of(a: PackedFloat32Array, b: PackedFloat32Array) -> Vector2:
	var lo := 0.0
	var hi := 0.0
	for v in a:
		if v < lo:
			lo = v
		elif v > hi:
			hi = v
	for v in b:
		if v < lo:
			lo = v
		elif v > hi:
			hi = v
	return Vector2(lo, hi)


## Faded to 0 over the grid's last EDGE texels (only the border rows and columns are visited).
func _edges(h: PackedFloat32Array, r: PackedFloat32Array) -> void:
	for j in SIZE:
		var fj := minf(j, SIZE - 1 - j)
		var row := j * SIZE
		if fj < EDGE:
			for i in SIZE:
				_edge_texel(h, r, row + i, minf(minf(i, SIZE - 1 - i), fj))
		else:
			for i in EDGE:
				_edge_texel(h, r, row + i, float(i))
				_edge_texel(h, r, row + SIZE - 1 - i, float(i))


static func _edge_texel(h: PackedFloat32Array, r: PackedFloat32Array, idx: int, f: float) -> void:
	if f < EDGE:
		var k := smoothstep(0.0, float(EDGE), f)
		h[idx] *= k
		r[idx] *= k
