extends SceneTree
## 0.1.13's cheaper, quicker updates, main.gd's side: where jobs run (api.jobs, else Godot's pool), "Fewer kept
## places on disk" (no write for a place one written this session covers by 75% or more), "Terraces with their
## cliffs" (which changes skip the calm waits), "Buildings kept per chunk" (the same field from the packed
## lists, and the gathering's time both ways), and the chunks' signatures kept on disk for a window's redo.
## Run from Zenith's client folder (uses its native library when there, for the timings):
##   godot --headless --audio-driver Dummy --path client -s <this add-on>/tests/update_test.gd

const Heights := preload("../scripts/heights.gd")
const FieldCache := preload("../scripts/field_cache.gd")
const Jobs := preload("../scripts/jobs.gd")
const Main := preload("../main.gd")

var fails := 0


func check(ok: bool, what: String) -> void:
	print(("ok   " if ok else "FAIL ") + what)
	if not ok:
		fails += 1


## Stands in for Zenith's api.jobs (add-on API 1.96): each job on its own thread.
class FakeJobs:
	extends RefCounted
	var released: Array = []
	var ran := 0
	var _threads := {}
	var _next := 1

	func run(fn: Callable, _label := "") -> int:
		var t := Thread.new()
		t.start(fn)
		_threads[_next] = t
		_next += 1
		ran += 1
		return _next - 1

	func is_done(id: int) -> bool:
		return not _threads[id].is_alive()

	func wait(id: int) -> void:
		_threads[id].wait_to_finish()

	func result(_id: int) -> Variant:
		return null

	func release(id: int) -> void:
		released.append(id)
		_threads.erase(id)


class FakeApi:
	extends RefCounted
	var jobs = null


class RefusingJobs:  # run() gives -1 as Zenith's does for an invalid Callable
	extends RefCounted
	func run(_fn: Callable, _label := "") -> int:
		return -1


class OldJobs:  # a jobs object without the calls used
	extends RefCounted
	func run(_fn: Callable) -> int:
		return 0


static func _work(out: Dictionary) -> void:
	var s := 0
	for k in 200000:
		s += k
	out["sum"] = s


func _initialize() -> void:
	_jobs_test()
	_overlap_test()
	_quick_test()
	_packs_test()
	_cache_test()
	print("update_test: %s" % ("PASS" if fails == 0 else "FAILS %d" % fails))
	quit(1 if fails else 0)


func _jobs_test() -> void:
	var api := FakeApi.new()
	check(Jobs.zenith_jobs(api) == null, "no api.jobs: Godot's pool")
	api.jobs = OldJobs.new()
	check(Jobs.zenith_jobs(api) == null, "an api.jobs without is_done, wait and release: Godot's pool")
	var fake := FakeJobs.new()
	api.jobs = fake
	check(Jobs.zenith_jobs(api) == fake, "api.jobs with run, is_done, wait and release: used")
	for jobs in [fake, null]:
		var out := {}
		var h := Jobs.start(jobs, _work.bind(out), false, "test")
		var spins := 0
		while not Jobs.is_done(h) and spins < 100000:
			spins += 1
			OS.delay_usec(100)
		Jobs.finish(h)
		check(out.get("sum") == 19999900000, "a job on %s ran and finished" % ("api.jobs" if jobs != null else "Godot's pool"))
	check(fake.ran == 1 and fake.released == [1], "api.jobs: one job run, then released")
	check(Jobs.is_done([]), "no job: done")
	# main.gd picks api.jobs with the setting on, Godot's pool with it off.
	var m = Main.new()
	m.api = api
	check(m._jobs() == fake, "main: api.jobs with 'Work on Zenith's job threads' on")
	m._values["zenith_jobs"] = false
	check(m._jobs() == null, "main: Godot's pool with it off (as before 0.1.13)")
	m.free()
	_real_jobs_test()


## Zenith's real add-on jobs (its addon_jobs.gd, found through ZENITH_CLIENT_DIR = Zenith's client folder), so a name mismatch fails here.
func _real_jobs_test() -> void:
	var path := OS.get_environment("ZENITH_CLIENT_DIR").path_join("scripts/addons/addon_jobs.gd")
	if not FileAccess.file_exists(path):
		print("skip real addon_jobs.gd (not at %s)" % path)
		return
	var real = load(path).new()
	var api := FakeApi.new()
	api.jobs = real
	check(Jobs.zenith_jobs(api) == real, "real addon_jobs.gd: used (names match)")
	var out := {}
	var h := Jobs.start(real, _work.bind(out), false, "test")
	check(not h.is_empty() and h[0] == real and int(h[1]) >= 0, "real addon_jobs.gd: job started on it")
	var spins := 0
	while not Jobs.is_done(h) and spins < 100000:
		spins += 1
		OS.delay_usec(100)
	Jobs.finish(h)
	check(out.get("sum") == 19999900000 and real.pending() == 0, "real addon_jobs.gd: ran, finished, released")
	var bad_out := {}
	var bad := Jobs.start(RefusingJobs.new(), _work.bind(bad_out), false, "test")
	check(bad[0] == null, "a refused job (-1) falls back to Godot's pool")
	Jobs.finish(bad)
	check(bad_out.get("sum") == 19999900000, "the refused job still ran")


func _overlap_test() -> void:
	var o := Vector2(-768.0, -768.0)
	check(is_equal_approx(FieldCache.overlap(o, o), 1.0), "a place covers itself")
	check(is_equal_approx(FieldCache.overlap(o, o + Vector2(256.0, 0.0)), 1280.0 / 1536.0), "256 tiles over: 83%")
	check(FieldCache.overlap(o, o + Vector2(1600.0, 0.0)) == 0.0, "apart: 0")
	var done := [o]
	check(Main._covered(done, o + Vector2(256.0, 0.0)), "83% covered: not written")
	check(Main._covered(done, o + Vector2(64.0, 64.0)), "a neighbour 64 tiles off (92%): not written")
	check(not Main._covered(done, o + Vector2(256.0, 256.0)), "69% covered: written")
	check(not Main._covered(done, o), "the same place: written again (its own file)")
	check(not Main._covered([], o), "nothing written yet: written")


func _quick_test() -> void:
	var m = Main.new()
	check(not m._quick_redo(), "no change: not quick")
	m._redo_chunks = {Vector2i(3, 4): true, Vector2i(5, 9): true}
	check(m._quick_redo(), "cliffs in chunks close together: quick")
	m._redo_chunks[Vector2i(20, 4)] = true
	check(not m._quick_redo(), "spread over 18 chunks: calm waits")
	m._redo_chunks = {Vector2i(3, 4): true}
	m._wide = true
	check(not m._quick_redo(), "a setting changed too: calm waits")
	m._wide = false
	m._values["quick_terraces"] = false
	check(not m._quick_redo(), "'Terraces with their cliffs' off: calm waits (as before 0.1.13)")
	m._values["quick_terraces"] = true
	m._values["window_redo"] = false
	check(not m._quick_redo(), "'Redo only round changes' off: calm waits")
	# _changed sorts a chunk's change: buildings are a patch, cliffs or water a chunk to redo, a setting wide.
	m._values["window_redo"] = true
	m._redo_chunks = {}
	m._changed(Vector2i(1, 1), Rect2(0, 0, 32, 32))
	check(m._redo_chunks.is_empty() and not m._wide, "buildings: a patch, no chunk to redo")
	m._changed(Vector2i(1, 2))
	check(m._redo_chunks.has(Vector2i(1, 2)) and not m._wide, "cliffs or water: the chunk to redo")
	m._changed()
	check(m._wide, "a setting: the whole field")
	m.free()


func _packs_test() -> void:
	var native = null
	var lib = load("res://scripts/native_library.gd")
	if lib != null and lib.ensure() and ClassDB.class_exists("TerrainFieldNative"):
		native = ClassDB.instantiate("TerrainFieldNative")
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var m = Main.new()
	var origin := Vector2(-768.0, -768.0)
	# A big base: 40,000 buildings over 600 chunks.
	for k in 600:
		var c := Vector2i(rng.randi_range(-22, 21), rng.randi_range(-22, 21))
		var list: Array = m._pads.get(c, []).duplicate()
		for n in 66:
			var half := Vector2(rng.randi_range(1, 5) * 0.5, rng.randi_range(1, 5) * 0.5)
			list.append([(Vector2(c) * 32.0 + Vector2(rng.randf_range(0.0, 32.0), rng.randf_range(0.0, 32.0))).snapped(Vector2(0.5, 0.5)), half])
		m._pads[c] = list
		m._pad_sigs[c] = Main._sig(list)
	for c in m._pads:
		m._pack_pads(c)
	var count := 0
	for c in m._pads:
		count += m._pads[c].size()
	var made := []
	for packed in [false, true]:
		var j := Heights.new()
		j.origin = origin
		j.channels = 3
		j.native = native
		var inputs := [{}, {}, {}, {}, m._pads.duplicate(), m._pad_sigs.duplicate(), m._pad_packs.duplicate() if packed else null]
		var t0 := Time.get_ticks_usec()
		Main._gather_and_run(j, inputs)
		made.append([j, (Time.get_ticks_usec() - t0) / 1000.0])
	var a: Heights = made[0][0]
	var b: Heights = made[1][0]
	check(a.image.get_data() == b.image.get_data() and a.pads_sig == b.pads_sig and a.pad_pairs == b.pad_pairs,
		"%d buildings: the same field from each chunk's packed list" % count)
	print("     gathering and working out (%s maths): lists %.1f ms, packed %.1f ms" % [
		"native" if native != null else "GDScript", made[0][1], made[1][1]])
	# A chunk read before the setting was on (no pack): its list converted on the worker, the same field.
	var some: Vector2i = m._pad_packs.keys()[0]
	m._pad_packs.erase(some)
	var c2 := Heights.new()
	c2.origin = origin
	c2.channels = 3
	c2.native = native
	Main._gather_and_run(c2, [{}, {}, {}, {}, m._pads.duplicate(), m._pad_sigs.duplicate(), m._pad_packs.duplicate()])
	check(c2.image.get_data() == a.image.get_data(), "a chunk without its pack: the same field")
	m.free()


func _cache_test() -> void:
	var dir := OS.get_temp_dir().path_join("te-update-test-%d" % OS.get_process_id())
	var a := Heights.new()
	a.origin = Vector2(-768.0, -768.0)
	a.channels = 3
	a.cliffs = [[Vector2(0.0, 0.5), Main._high_side("west-to-east")]]
	a.cliffs_sig = PackedInt64Array([1, 5, 5])
	a.cliff_chunk_sigs = {Vector2i(0, 0): [1, 5, 5]}
	a.run()
	check(a.layers.cliff_chunks == {Vector2i(0, 0): [1, 5, 5]} and a.layers.wet_chunks == null,
		"the stages keep each chunk's cliffs signature (no water: not known)")
	var path := FieldCache.file_for(dir.path_join("map"), a.origin)
	FieldCache.write(path, [1], a.origin, 3, a.field_key, a.layers.copy(true), dir, 1 << 30)
	var got := FieldCache.read(path, [1])
	check(not got.is_empty() and got["layers"].cliff_chunks == {Vector2i(0, 0): [1, 5, 5]} and got["layers"].wet_chunks == null,
		"kept on disk and read back")
	# A job without chunk signatures (as 0.1.12 made): not known, so the next can't use a window.
	var b := Heights.new()
	b.origin = a.origin
	b.channels = 3
	b.cliffs = a.cliffs
	b.cliffs_sig = PackedInt64Array([1, 6, 6])
	b.run()
	check(b.layers.cliff_chunks == null, "cliffs without chunk signatures: not known")
	FieldCache.prune(dir, 0)
	DirAccess.remove_absolute(dir.path_join("map"))
	DirAccess.remove_absolute(dir)
	check(not DirAccess.dir_exists_absolute(dir), "the test's own folder removed")
