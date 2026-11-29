extends RefCounted
## Where the add-on's work runs (0.1.13, the setting `zenith_jobs`, "Work on Zenith's job threads"): with a
## Zenith that has api.jobs (add-on API 1.96: its job pool's far lane, which the render thread never takes
## a job from), there; else, or with the setting off, on Godot's WorkerThreadPool as before 0.1.13 (where
## the render thread can pick up a field's 40-60 ms job and hold every draw until it ends).
## A job's handle remembers where it runs, so a setting changed meanwhile still finishes it there.
## Static functions only.


## Zenith's api.jobs if it has the calls used here, else null.
static func zenith_jobs(api):
	if api == null:
		return null
	var j = api.get("jobs")
	if j is Object and j.has_method("run") and j.has_method("poll") and j.has_method("wait"):
		return j
	return null


## Starts `fn` on `jobs` (api.jobs, or null for Godot's pool): its handle.
static func start(jobs, fn: Callable, urgent: bool, label: String) -> Array:
	if jobs != null:
		return [jobs, jobs.run(fn)]
	return [null, WorkerThreadPool.add_task(fn, urgent, label)]


## Whether the job has ended (an empty handle: no job).
static func is_done(h: Array) -> bool:
	if h.is_empty():
		return true
	if h[0] != null:
		return bool(h[0].poll(h[1]))
	return WorkerThreadPool.is_task_completed(int(h[1]))


## Waits for the job and lets it go (its result freed on the main thread, by Zenith's pool).
static func finish(h: Array) -> void:
	if h.is_empty():
		return
	if h[0] != null:
		h[0].wait(h[1])
		if h[0].has_method("release"):
			h[0].release(h[1])
	else:
		WorkerThreadPool.wait_for_task_completion(int(h[1]))
