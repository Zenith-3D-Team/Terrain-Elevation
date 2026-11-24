extends SceneTree
## 0.1.12: a field's line goes to Zenith's log only for a game's first field, unless the setting
## `field_notes` is on (a print waits for the log's write: 0.1-1 s a field with the log on a hard disk).
## Run: godot --headless --path <Zenith's client> -s <this folder>/tests/notes_test.gd

class FakeApi:
	extends RefCounted
	var notes: Array = []
	func note(text: String) -> void:
		notes.append(text)


func _init() -> void:
	var ok := true
	var main = load(get_script().resource_path.get_base_dir().path_join("../main.gd")).new()
	var api := FakeApi.new()
	main.api = api
	for i in 5:
		main._field_note("field %d" % i)
	if api.notes != ["field 0"]:
		ok = false
		printerr("default: expected only the first field noted, got %s" % [api.notes])
	main._noted = false  # a new game (_forget_all)
	main._field_note("next game")
	if api.notes.size() != 2:
		ok = false
		printerr("a new game's first field not noted: %s" % [api.notes])
	main._values["field_notes"] = true
	for i in 3:
		main._field_note("on %d" % i)
	if api.notes.size() != 5:
		ok = false
		printerr("field_notes on: expected every field noted, got %s" % [api.notes])
	main.free()
	print("notes_test: %s" % ("PASS" if ok else "FAIL"))
	quit(0 if ok else 1)
