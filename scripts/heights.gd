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
## "Redo only round changes" (`window`, 0.1.13): cliffs or water that changed in a few chunks redo their stage
## in a square window round those chunks, not the whole grid, to the same floats where it shows.
## Texels round a changed chunk (past the cliffs' blend band) whose terrace can change: a texel's carried
## value comes from band ground within its own distance (36 texels where a terrace shows, 44.5 for the
## blur's 6 texels round it).
const WINDOW_REACH := 52
## Texels the window reaches past those, so every texel the result is taken from sees all it depends on.
const WINDOW_MARGIN := 52
## Water: a texel's distance matters up to the widest shore (96 tiles: 49 texels); the window keeps it exact
## that far round the changed chunks, and further out leaves the old (also past every shore).
const WATER_REACH := 50
const WATER_MARGIN := 51
## A window this big a share of the grid or more: the whole grid instead (it would gain little).
const WINDOW_MOST := 0.4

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
## "Redo only round changes" (0.1.13): cliffs or water that changed in only some chunks redo their stage in a
## window round them (`cliff_chunk_sigs` / `wet_chunk_sigs` against the layers'), to the same floats.
var window := false
## Each chunk's signature of its cliffs / water (main.gd's), for the chunks in the field's square.
var cliff_chunk_sigs := {}
var wet_chunk_sigs := {}
## "Buildings kept per chunk" (0.1.13): the buildings as position, half size pairs, gathered from each chunk's
## packed list (instead of `pads`, which then stays empty).
var pad_pairs := PackedVector2Array()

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
## Texels the cliffs' / water's window covered (0: the whole grid, or not redone).
var cliff_window := 0
var water_window := 0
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
	# Each chunk's cliffs / water signature the stages were made from (null: not known, a window can't be used).
	var cliff_chunks = null
	var wet_chunks = null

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
		c.cliff_chunks = cliff_chunks
		c.wet_chunks = wet_chunks
		if with_out:
			c.out_key = out_key
			c.out_full = out_full
			c.out_ground = out_ground
			c.out_data = out_data
		return c


func _ensure_native() -> Object:
	if native == null and ClassDB.class_exists(&"TerrainFieldNative"):
		native = ClassDB.instantiate(&"TerrainFieldNative")
	return native


func run() -> void:
	var t0 := Time.get_ticks_msec()
	var n := SIZE * SIZE
	var nat := _ensure_native()
	if layers == null:
		layers = Layers.new()
	var l := layers
	if pad_pairs.is_empty() and not pads.is_empty():
		pad_pairs = _pad_pairs()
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
		if with_cliffs and window and _cliffs_windowed(l):
			l.cliffs_key = cliffs_key
		else:
			_cliffs_whole(l, with_cliffs, cliffs_key)
	# (A chunk with cliffs always has a signature: none with cliffs there means they aren't known.)
	l.cliff_chunks = cliff_chunk_sigs if not cliff_chunk_sigs.is_empty() or cliffs.is_empty() else null
	var with_water := shore > 0.0 and not wet_chunks.is_empty()
	var water_key := [origin, wet_sig] if with_water else []
	if with_water:
		if l.water_key != water_key:
			if not (window and _water_windowed(l)):
				l.water = nat.water_distance(SIZE, origin, STEP, wet_chunks) if nat != null else PackedFloat32Array()
				redone.append("water")
			l.water_key = water_key
		l.wet_chunks = wet_chunk_sigs if not wet_chunk_sigs.is_empty() else null
	_after_water(l, n, t0, hills_key, cliffs_key, with_cliffs, water_key, with_water)


## The cliffs' stage over the whole grid.
func _cliffs_whole(l: Layers, with_cliffs: bool, cliffs_key: Array) -> void:
	var n := SIZE * SIZE
	l.raise = PackedFloat32Array()
	l.raise.resize(n)
	l.near = PackedFloat32Array()
	l.near.resize(n)
	var nat := _ensure_native()
	if with_cliffs and nat != null:
		var rn: Array = nat.cliffs(SIZE, origin, STEP, _cliff_floats(cliffs), seat, trace, cliff_height)
		l.raise = rn[0]
		l.near = rn[1]
		redone.append("cliffs")
	l.cliffs_key = cliffs_key


## The chunks whose signature differs between `old` and `now`, either way (a chunk in only one of them too).
static func changed_chunks(old: Dictionary, now: Dictionary) -> Array:
	var out: Array = []
	for c in now:
		if old.get(c) != now[c]:
			out.append(c)
	for c in old:
		if not now.has(c):
			out.append(c)
	return out


## The texels round `chunks` (each chunk's 16 x 16, grown by `pad` then `reach`) a stage is taken from, and the
## square window (that grown by `margin`, inside the grid) it is worked out over: [Rect2i, Rect2i]. [Rect2i()]
## when nothing of them is in the grid; [] when the window would be WINDOW_MOST of the grid or more.
static func window_for(field_origin: Vector2, chunks: Array, pad: int, reach: int, margin: int) -> Array:
	var per := int(CHUNK / STEP)
	var lo := Vector2i(1 << 30, 1 << 30)
	var hi := Vector2i(-(1 << 30), -(1 << 30))
	for c in chunks:
		var p := Vector2i(floori((c.x * CHUNK - field_origin.x) / STEP), floori((c.y * CHUNK - field_origin.y) / STEP))
		lo = lo.min(p)
		hi = hi.max(p + Vector2i(per, per))
	var grid := Rect2i(0, 0, SIZE, SIZE)
	var out := Rect2i(lo, hi - lo).grow(pad + reach).intersection(grid)
	if not out.has_area():
		return [Rect2i()]
	var win := out.grow(margin).intersection(grid)
	var side := maxi(win.size.x, win.size.y)
	if float(side * side) >= WINDOW_MOST * SIZE * SIZE:
		return []
	# Square (the native maths takes one), still inside the grid and holding `win`.
	var at := Vector2i(mini(win.position.x, SIZE - side), mini(win.position.y, SIZE - side))
	return [out, Rect2i(at, Vector2i(side, side))]


## The cliffs that changed in only some chunks: their stage worked out in a window round those chunks and put
## over the last one's there (copies: the kept arrays aren't written into). False: the whole grid instead
## (the stage made otherwise, its chunks not known, or the window too big).
func _cliffs_windowed(l: Layers) -> bool:
	var n := SIZE * SIZE
	if l.cliff_chunks == null or cliff_chunk_sigs.is_empty() or l.raise.size() != n or l.near.size() != n:
		return false
	var old: Array = l.cliffs_key
	if old.is_empty():
		var had: Dictionary = l.cliff_chunks
		if not had.is_empty():
			return false  # (cliffs there, at a cliff height of 0)
	elif old.size() != 5 or old[0] != origin or old[1] != cliff_height or old[3] != seat or old[4] != trace:
		return false
	var chunks := changed_chunks(l.cliff_chunks, cliff_chunk_sigs)
	if chunks.is_empty():
		return false
	var rad := int(ceil(CLIFF_NEAR / STEP))
	var w := window_for(origin, chunks, rad + 2, WINDOW_REACH, WINDOW_MARGIN)
	if w.is_empty():
		return false
	if w.size() == 1:
		redone.append("cliffs (none in the grid)")
		return true
	var out: Rect2i = w[0]
	var win: Rect2i = w[1]
	var side := win.size.x
	var worg := origin + Vector2(win.position) * STEP
	# The cliffs that reach the window, in their order (the sums in each texel the same as the whole grid's).
	var list: Array = []
	for c in cliffs:
		var at: Vector2 = c[0]
		var ci := int(floor((at.x - worg.x) / STEP))
		var cj := int(floor((at.y - worg.y) / STEP))
		if ci >= -rad - 1 and cj >= -rad - 1 and ci <= side + rad and cj <= side + rad:
			list.append(c)
	var rw := PackedFloat32Array()
	var nw := PackedFloat32Array()
	rw.resize(side * side)
	nw.resize(side * side)
	var nat := _ensure_native()
	if not list.is_empty() and nat != null:
		var rn: Array = nat.cliffs(side, worg, STEP, _cliff_floats(list), seat, trace, cliff_height)
		rw = rn[0]
		nw = rn[1]
	var raise := l.raise.duplicate()
	var near := l.near.duplicate()
	for j in range(out.position.y, out.end.y):
		var row := j * SIZE
		var wrow := (j - win.position.y) * side - win.position.x
		for i in range(out.position.x, out.end.x):
			raise[row + i] = rw[wrow + i]
			near[row + i] = nw[wrow + i]
	l.raise = raise
	l.near = near
	cliff_window = side * side
	redone.append("cliffs (window %d x %d)" % [side, side])
	return true


## The water that changed in only some chunks: its distances worked out in a window round them, exact as far
## as the widest shore reaches (WATER_REACH), the old ones kept further out (past every shore there too).
func _water_windowed(l: Layers) -> bool:
	var n := SIZE * SIZE
	if l.wet_chunks == null or wet_chunk_sigs.is_empty() or l.water.size() != n or l.water_key.size() != 2 			or l.water_key[0] != origin:
		return false
	var chunks := changed_chunks(l.wet_chunks, wet_chunk_sigs)
	if chunks.is_empty():
		return false
	var w := window_for(origin, chunks, 1, WATER_REACH, WATER_MARGIN)
	if w.is_empty():
		return false
	if w.size() == 1:
		redone.append("water (none in the grid)")
		return true
	var out: Rect2i = w[0]
	var win: Rect2i = w[1]
	var side := win.size.x
	var worg := origin + Vector2(win.position) * STEP
	# Only the chunks over the window (a distance is a least, whatever the order).
	var area := Rect2(worg - Vector2(CHUNK, CHUNK), Vector2(side * STEP + CHUNK, side * STEP + CHUNK))
	var some := {}
	for c in wet_chunks:
		if area.has_point(Vector2(c) * CHUNK):
			some[c] = wet_chunks[c]
	var dw := PackedFloat32Array()
	var nat := _ensure_native()
	if not some.is_empty() and nat != null:
		dw = nat.water_distance(side, worg, STEP, some)
	var water := l.water.duplicate()
	for j in range(out.position.y, out.end.y):
		var row := j * SIZE
		var wrow := (j - win.position.y) * side - win.position.x
		for i in range(out.position.x, out.end.x):
			water[row + i] = dw[wrow + i] if not dw.is_empty() else 1.0e9
	l.water = water
	water_window = side * side
	redone.append("water (window %d x %d)" % [side, side])
	return true


## The stages after the water: the ground, the pads and the image (run()'s second half).
func _after_water(l: Layers, n: int, t0: int, hills_key: Array, cliffs_key: Array, with_cliffs: bool, water_key: Array,
		with_water: bool) -> void:
	var nat := _ensure_native()
	if nat == null:
		return
	var base_key := [hills_key, cliffs_key, water_key, shore if with_water else 0.0]
	if l.base_key != base_key or l.full.size() != n:
		var b: Array = nat.base(l.hills, l.raise, l.water if with_water else PackedFloat32Array(), SIZE, STEP,
			shore, EDGE, with_cliffs)
		l.ground = b[0]
		l.full = b[1]
		l.lift = b[2]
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
	if not pad_pairs.is_empty():
		full = nat.pads(full, SIZE, origin, STEP, pad_pairs, PAD_MARGIN)
		h = nat.pads(h, SIZE, origin, STEP, pad_pairs, PAD_MARGIN)
		redone.append("buildings")
	lift = l.lift
	var tint_n := l.near if channels >= 3 and near_cliffs and l.near.size() == n else PackedFloat32Array()
	var data: PackedFloat32Array = nat.interleave(full, h, tint_n, channels)
	image = Image.create_from_data(SIZE, SIZE, false, Image.FORMAT_RGBF if channels >= 3 else Image.FORMAT_RGF, data.to_byte_array())
	_keep_out(l, out_key, full, h, data)
	field_key = [out_key, pads_sig]
	millis = Time.get_ticks_msec() - t0


## World x, z of texel (i, j)'s centre.
func _centre(i: int, j: int) -> Vector2:
	return origin + Vector2(i + 0.5, j + 0.5) * STEP


## The hills' noise in native C++; returns the populated array.
func _hills_into(h: PackedFloat32Array, i0: int, i1: int, j0: int, j1: int) -> PackedFloat32Array:
	var nat := _ensure_native()
	if nat == null:
		return h
	return nat.hills(h, SIZE, origin, STEP, noise_seed, height, hill_size, detail, i0, i1, j0, j1)


## The cliffs for the native code (TerrainFieldNative.cliffs): 11 floats each, its position, its high
## side, its line's kind (cliff_line's, or a straight 4-tile run through its position as _cliffs takes
## it) and points.
func _cliff_floats(list: Array) -> PackedFloat32Array:
	var f := PackedFloat32Array()
	f.resize(list.size() * 11)
	for k in list.size():
		var c: Array = list[k]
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
	for k in pad_pairs.size() / 2:
		var at: Vector2 = pad_pairs[k * 2]
		var reach: Vector2 = pad_pairs[k * 2 + 1] + Vector2(PAD_MARGIN, PAD_MARGIN)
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
		var at: Vector2 = pad_pairs[k * 2]
		var half: Vector2 = pad_pairs[k * 2 + 1]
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
