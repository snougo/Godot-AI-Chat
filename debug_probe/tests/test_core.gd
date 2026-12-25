extends Node

# Self-test for the probe's pure-logic parts (schema, check, diff, paths, values, scan planning,
# the capability contract self-check and the step runner). Run this scene with debug_launch (or
# F6 beside it) and read its prints: it needs no editor-side channel and no game.
#
#   res://debug_probe/tests/test_core.tscn
#
# Every assertion that fails prints one FAIL line; the last line is the summary
# ("TESTS: N passed, M failed").

# --- Constants ---

const Schema := preload("res://debug_probe/core/schema.gd")
const Check := preload("res://debug_probe/core/check.gd")
const Diff := preload("res://debug_probe/core/diff.gd")
const SamplePath := preload("res://debug_probe/core/sample_path.gd")
const Value := preload("res://debug_probe/core/value.gd")
const SpaceScan := preload("res://debug_probe/core/space_scan.gd")
const ProbeContext := preload("res://debug_probe/core/probe_context.gd")
const StepRunner := preload("res://debug_probe/core/step_runner.gd")
const FakeObserver := preload("res://debug_probe/tests/support/fake_observer.gd")
const FakeInput := preload("res://debug_probe/tests/support/fake_input.gd")
const BrokenInput := preload("res://debug_probe/tests/support/broken_input.gd")
const BrokenObserver := preload("res://debug_probe/tests/support/broken_observer.gd")

# --- Private Vars ---

var _passed: int = 0
var _failed: int = 0

# --- Built-in Functions ---

func _ready() -> void:
	# The probe injected by debug_launch pauses the tree in its own _ready; this node's _ready
	# runs regardless, and the tests below are synchronous.
	_test_schema()
	_test_check()
	_test_diff()
	_test_sample_path()
	_test_value()
	_test_space_scan()
	_test_contract()
	_test_runner()
	print("TESTS: %d passed, %d failed" % [_passed, _failed])
	# Let the editor read the prints and the probe finish its hello before the game leaves: a
	# scene that quits inside _ready loses its stdout and its handshake.
	for i: int in 30:
		await get_tree().process_frame
	get_tree().quit()

# --- Private Functions ---

func _ok(p_name: String, p_condition: bool, p_detail: String = "") -> void:
	if p_condition:
		_passed += 1
		return
	_failed += 1
	print("FAIL %s | %s" % [p_name, p_detail])


func _eq(p_name: String, p_actual: Variant, p_expected: Variant) -> void:
	var same: bool = typeof(p_actual) == typeof(p_expected) and p_actual == p_expected
	_ok(p_name, same, "got %s, expected %s" % [str(p_actual), str(p_expected)])


func _has_row(p_rows: Variant, p_fragment: String) -> bool:
	var rows: Array = p_rows if typeof(p_rows) == TYPE_ARRAY else []
	for row: Variant in rows:
		if str(row).contains(p_fragment):
			return true
	return false


func _has_error(p_context: ProbeContext, p_fragment: String) -> bool:
	for problem: String in p_context.contract_errors:
		if problem.contains(p_fragment):
			return true
	return false


func _test_schema() -> void:
	_ok("schema.string", Schema.check("x", "string").is_empty())
	_ok("schema.string rejects", not Schema.check(1, "string").is_empty())
	_ok("schema.number int", Schema.check(1, "number").is_empty())
	_ok("schema.number float", Schema.check(1.5, "number").is_empty())
	_ok("schema.any", Schema.check({"a": 1}, "any").is_empty())
	_ok("schema.null descriptor", Schema.check({"anything": true}, null).is_empty())
	_ok("schema.array ok", Schema.check(["a", "b"], {"array": "string"}).is_empty())
	_ok("schema.array names index", Schema.check(["a", 2], {"array": "string"}).contains("[1]"))
	_ok("schema.array rejects", not Schema.check("a", {"array": "string"}).is_empty())
	var desc: Dictionary = {"object": {"key": "string"}, "optional": {"n": "number"}}
	_ok("schema.object ok", Schema.check({"key": "k"}, desc).is_empty())
	_ok("schema.object optional ok", Schema.check({"key": "k", "n": 2}, desc).is_empty())
	_ok("schema.object missing", Schema.check({}, desc).contains("missing field 'key'"))
	_ok("schema.object unknown", Schema.check({"key": "k", "oops": 1}, desc).contains("unknown field 'oops'"))
	_ok("schema.object bad field", Schema.check({"key": 5}, desc).contains("key:"))
	_ok("schema.enum", Schema.check("left", {"enum": ["left", "right"]}).is_empty())
	_ok("schema.enum rejects", not Schema.check("up", {"enum": ["left", "right"]}).is_empty())
	_ok("schema.one_of", Schema.check(3, {"one_of": ["string", "number"]}).is_empty())
	_ok("schema.one_of rejects", not Schema.check(true, {"one_of": ["string", "number"]}).is_empty())
	_eq("schema.describe", Schema.describe({"object": {"key": "string"}}), "{key: a string}")
	_ok("schema.payload_error", Schema.payload_error("click", 5, {"object": {"key": "string"}}).contains("malformed"))
	_ok("schema.check entry accepts focus", Schema.check({"sample": "ui", "op": "==", "value": 1}, Check.SCHEMA_ENTRY).is_empty())
	_ok("schema.check entry rejects op", not Schema.check({"op": "~=", "value": 1}, Check.SCHEMA_ENTRY).is_empty())
	_ok("schema.check payload array", Schema.check([{"op": "has"}], Check.SCHEMA_PAYLOAD).is_empty())


func _test_check() -> void:
	var context := MapContext.new()
	# Keys containing "/" (props keys are node paths) must be addressed with the segment-array
	# form; a plain string path is for structures without slashes (like "texts/HUD.Ok" in "ui").
	context.data = {"props": {"/root/P": {"hp": 10, "name": "Hero", "tags": ["a", "b"], "pos": [1.0, 2.0]},
		"ui": {"texts": {"HUD.Ok": "Ok"}}}}
	var checks: Array = [
		{"sample": "props", "path": ["/root/P", "hp"], "op": "==", "value": 10.0},
		{"sample": "props", "path": "ui/texts/HUD.Ok", "op": "==", "value": "Ok"},
		{"sample": "props", "path": ["/root/P", "hp"], "op": ">=", "value": 10},
		{"sample": "props", "path": ["/root/P", "tags"], "op": "contains", "value": "b"},
		{"sample": "props", "path": ["/root/P", "pos"], "op": "==", "value": [1, 2]},
		{"sample": "props", "path": ["/root/P", "hp"], "op": "has"},
		{"sample": "props", "path": ["/root/P", "nope"], "op": "has"},
		{"sample": "props", "path": ["/root/P", "nope"], "op": "missing"},
		{"sample": "props", "path": ["/root/P", "hp"], "op": "missing"},
		{"sample": "props", "path": ["/root/P", "nope"], "op": "==", "value": 1},
		{"sample": "nope", "path": "", "op": "has"},
		{"sample": "props", "path": ["/root/P", "hp"], "op": "~=", "value": 1},
		{"sample": "props", "path": ["/root/P", "hp"], "op": "=="},
		"not an object",
	]
	var rows: Array[Dictionary] = Check.run(checks, context, 3)
	_eq("check row per entry", rows.size(), checks.size())
	for row: Dictionary in rows:
		_eq("check row offset", int(row.get("at", -1)), 3)
	_ok("check eq int/float", bool(rows[0].pass), str(rows[0]))
	_ok("check path string", bool(rows[1].pass), str(rows[1]))
	_ok("check numeric >=", bool(rows[2].pass), str(rows[2]))
	_ok("check contains", bool(rows[3].pass), str(rows[3]))
	_ok("check deep eq", bool(rows[4].pass), str(rows[4]))
	_ok("check has found", bool(rows[5].pass), str(rows[5]))
	_ok("check has missing", not bool(rows[6].pass), str(rows[6]))
	_ok("check missing passes", bool(rows[7].pass), str(rows[7]))
	_ok("check missing fails", not bool(rows[8].pass), str(rows[8]))
	_ok("check path not found", str(rows[9].get("error", "")).contains("path not found"), str(rows[9]))
	_ok("check unknown sample", str(rows[10].get("error", "")).contains("unknown sample"), str(rows[10]))
	_ok("check unknown op", str(rows[11].get("error", "")).contains("unknown op"), str(rows[11]))
	_ok("check missing value", str(rows[12].get("error", "")).contains("needs a 'value'"), str(rows[12]))
	_ok("check not an object", str(rows[13].get("error", "")).contains("must be an object"), str(rows[13]))


func _test_diff() -> void:
	var same: Dictionary = Diff.compare({"a": 1, "b": [1, 2]}, {"a": 1.0, "b": [1.0, 2.0]})
	_ok("diff identical", bool(same.identical) and int(same.count) == 0, str(same))
	var changed: Dictionary = Diff.compare({"a": 1, "b": [1, 2]}, {"a": 2, "b": [1, 2, 3], "c": true})
	_ok("diff not identical", not bool(changed.identical))
	_ok("diff reports leaf", _has_row(changed.differences, "/a"), str(changed))
	_ok("diff reports size", _has_row(changed.differences, "/b/size"), str(changed))
	_ok("diff reports new key", _has_row(changed.differences, "/c"), str(changed))


func _test_sample_path() -> void:
	var data: Dictionary = {"texts": {"HUD.Ok": "Ok"}, "count": 3, "pos": Vector3(1, 2, 3), "items": [10, 20]}
	_ok("path dict", bool(SamplePath.resolve(data, "texts/HUD.Ok").get("found", false)))
	_ok("path missing", not bool(SamplePath.resolve(data, "texts/Nope").get("found", true)))
	_eq("path vector component", SamplePath.resolve(data, "pos/y").value, 2.0)
	_eq("path array index", SamplePath.resolve(data, "items/1").value, 20)
	_ok("path array out of range", not bool(SamplePath.resolve(data, "items/5").get("found", true)))
	_eq("path segment array", SamplePath.resolve(data, ["items", "0"]).value, 10)


func _test_value() -> void:
	var vec: Array = Value.simplify(Vector3(1.12345, 2.0, 3.0))
	_ok("value vec3 rounded", absf(float(vec[0]) - 1.123) < 0.0001 and float(vec[1]) == 2.0, str(vec))
	_eq("value stringname", Value.simplify(&"abc"), "abc")
	var color: Array = Value.simplify(Color(1, 0, 0, 0.5))
	_eq("value color", color.size(), 4)
	var node := Node.new()
	node.name = "ProbeTestNode"
	# A node only has a path inside the tree; simplify() reports that path.
	add_child(node)
	_ok("value object path", str(Value.simplify(node)).contains("ProbeTestNode"))
	remove_child(node)
	node.free()
	var cyclic: Array = []
	cyclic.append(cyclic)
	_ok("value depth limit", str(Value.simplify(cyclic)).contains("depth limit"), str(Value.simplify(cyclic)))


func _test_space_scan() -> void:
	var plan: Dictionary = SpaceScan._plan({"spread": 180.0, "step": 10.0})
	_eq("scan plan rays", (plan.angles as Array).size(), 19)
	_ok("scan plan step", absf(float(plan.step) - 10.0) < 0.001, str(plan.step))
	_eq("scan flat single ray", (SpaceScan._plan({"spread": 0.0}).angles as Array).size(), 1)
	var clamped: Dictionary = SpaceScan._plan({"spread": 1000.0, "step": 0.0, "need": 999.0, "length": 5.0})
	_ok("scan spread clamp", float(clamped.spread) <= 359.0, str(clamped.spread))
	_ok("scan need clamp", float(clamped.need) <= 5.0, str(clamped.need))
	_ok("scan rays capped", (clamped.angles as Array).size() <= 180, str((clamped.angles as Array).size()))

	var rows: Array[Dictionary] = []
	var angles: Array[float] = [-20.0, -10.0, 0.0, 10.0, 20.0]
	var distances: Array[float] = [10.0, 10.0, 2.0, 10.0, 10.0]
	for i: int in angles.size():
		rows.append({"angle": angles[i], "distance": distances[i]})
	var out: Dictionary = {}
	SpaceScan._summarize(out, rows, {"step": 10.0, "need": 8.0, "length": 10.0},
		{"dim": 2, "point": Vector2.ZERO, "base": Vector2.RIGHT, "up": Vector3.UP})
	_ok("scan passable", bool(out.get("passable", false)))
	_eq("scan two open spans", (out.get("open_spans", []) as Array).size(), 2)
	_ok("scan widest span", absf(float((out.get("widest", {}) as Dictionary).get("span", 0.0)) - 20.0) < 0.001,
		str(out.get("widest", {})))
	_eq("scan steer heading", float((out.get("steer", {}) as Dictionary).get("angle", 99.0)), -20.0)
	_eq("scan forward blocked", bool((out.get("forward", {}) as Dictionary).get("clear", true)), false)
	_eq("scan nearest", float((out.get("nearest", {}) as Dictionary).get("distance", -1.0)), 2.0)


func _test_contract() -> void:
	var host := Node.new()
	add_child(host)
	var context: ProbeContext = ProbeContext.new(host, [FakeInput, BrokenInput], [FakeObserver, BrokenObserver])
	_ok("contract broken input named", _has_error(context, "broken_input.gd"), str(context.contract_errors))
	_ok("contract broken observer named", _has_error(context, "broken_observer.gd"), str(context.contract_errors))
	_ok("contract good input registered", context.input_keys().has("mark"), str(context.input_keys()))
	_ok("contract good observer registered", context.observe_keys().has("test"), str(context.observe_keys()))
	var schemas: Dictionary = context.schemas()
	_ok("contract schema advertised", schemas.has("mark") and (schemas.mark as Dictionary).has("payload"))
	_ok("contract features", context.features().has("until") and context.features().has("delta"))
	var step: Dictionary = context.step_schema()
	_ok("contract step schema", step.has("object") and (step.optional as Dictionary).has("until"))

	context.results = []
	FakeInput.calls.clear()
	context.apply_plan([{"at": 0, "mark": {"n": "not a number"}}], 0)
	_ok("plan bad payload reported", context.results.size() == 1 and str(context.results[0]).contains("malformed"),
		str(context.results))
	_ok("plan bad payload not applied", FakeInput.calls.is_empty())
	context.results = []
	context.apply_plan([{"at": 0, "mark": {"n": 7, "note": "ok"}}], 0)
	_ok("plan good payload applied", context.results.size() == 1 and int(context.results[0].get("n", 0)) == 7
		and FakeInput.calls.size() == 1, str(context.results))
	context.results = []
	context.apply_plan([{"at": 1, "mark": {"n": 1}}], 0)
	_ok("plan other offset skipped", context.results.is_empty() and FakeInput.calls.size() == 1)
	host.queue_free()


# Builds a fresh context + runner around the fake capabilities and a recorder of finished events.
func _new_runner() -> Array:
	var host := Node.new()
	add_child(host)
	var context: ProbeContext = ProbeContext.new(host, [FakeInput], [FakeObserver])
	var runner: StepRunner = StepRunner.new(context, 600)
	var events: Array = []
	runner.finished.connect(func(_p_payload: Dictionary, p_ok: bool, p_body: Variant, p_code: String) -> void:
		events.append({"ok": p_ok, "code": p_code, "body": p_body}))
	return [runner, context, events]


# Feeds physics frames until the runner stops (or the safety cap is hit); returns frames fed.
func _run_frames(p_runner: StepRunner, p_cap: int) -> int:
	var ticks: int = 0
	while p_runner.is_running() and ticks < p_cap:
		p_runner.on_frame_end()
		ticks += 1
	return ticks


func _test_runner() -> void:
	# Default step: last frame only is sampled; frames counted from 0.
	var made: Array = _new_runner()
	var runner: StepRunner = made[0]
	var events: Array = made[2]
	_ok("runner start", runner.start({"frames": 3, "watch": ["test"]}))
	_eq("runner ticks", _run_frames(runner, 100), 3)
	_eq("runner finished once", events.size(), 1)
	var body: Dictionary = events[0].body if not events.is_empty() else {}
	_eq("runner success code empty", str(events[0].get("code", "?")), "")
	_eq("runner frame_start", int(body.get("frame_start", -1)), 0)
	_eq("runner frame_end", int(body.get("frame_end", -1)), 3)
	_eq("runner default sample count", (body.get("samples", []) as Array).size(), 1)
	_eq("runner sample frame", int(body.samples[0].frame), 3)
	_eq("runner sample value", int(body.samples[0].test.count), 2)
	_eq("runner clocks", int((body.get("clocks", {}) as Dictionary).get("physics", -1)), 3)
	_eq("runner no delta field", body.has("delta"), false)
	_ok("runner idle after finish", not runner.is_running())

	# Clamped frame counts are reported, not silent.
	var clamped: Array = _new_runner()
	_ok("runner clamp start", clamped[0].start({"frames": 0}))
	_eq("runner clamp ticks", _run_frames(clamped[0], 100), 1)
	_ok("runner clamp reported", _has_row(clamped[2][0].body.results, "clamped"), str(clamped[2][0].body.results))

	# An unknown unit falls back to physics and says so.
	var bad_unit: Array = _new_runner()
	_ok("runner bad unit start", bad_unit[0].start({"frames": 1, "unit": "seconds"}))
	_run_frames(bad_unit[0], 10)
	_eq("runner bad unit falls back", str(bad_unit[2][0].body.get("unit", "")), "physics")
	_ok("runner bad unit reported", _has_row(bad_unit[2][0].body.results, "unknown unit"),
		str(bad_unit[2][0].body.results))

	# A sample offset the step cannot reach is reported like a dropped plan entry.
	var sampled: Array = _new_runner()
	_ok("runner samples start", sampled[0].start({"frames": 4, "samples": [0, 10], "watch": ["test"]}))
	_run_frames(sampled[0], 100)
	var sampled_body: Dictionary = sampled[2][0].body
	_eq("runner samples kept", (sampled_body.samples as Array).size(), 1)
	_eq("runner first sample frame", int(sampled_body.samples[0].frame), 1)
	_ok("runner sample offset reported", _has_row(sampled_body.results, "sample offset 10"), str(sampled_body.results))

	# "until": the step ends at the first frame a condition passes.
	var stopped: Array = _new_runner()
	_ok("runner until start", stopped[0].start({"frames": 50,
		"until": {"sample": "test", "path": "count", "op": ">=", "value": 3}}))
	_eq("runner until ticks", _run_frames(stopped[0], 100), 4)
	var stopped_body: Dictionary = stopped[2][0].body
	_eq("runner until frame_end", int(stopped_body.get("frame_end", -1)), 4)
	_eq("runner until frame_start", int(stopped_body.get("frame_start", -2)), 0)
	var until: Dictionary = stopped_body.get("until", {})
	_eq("runner until met", bool(until.get("met", false)), true)
	_eq("runner until at", int(until.get("at", -1)), 3)
	_eq("runner until index", int(until.get("index", -1)), 0)
	_eq("runner until actual", int((until.get("result", {}) as Dictionary).get("actual", -1)), 3)
	_eq("runner until samples dropped", (stopped_body.samples as Array).size(), 0)

	# "until" never met: the step runs its full length and keeps the last evaluation.
	var unmet: Array = _new_runner()
	_ok("runner until unmet start", unmet[0].start({"frames": 5,
		"until": [{"sample": "test", "path": "count", "op": ">=", "value": 100}]}))
	_eq("runner until unmet ticks", _run_frames(unmet[0], 100), 5)
	var unmet_until: Dictionary = unmet[2][0].body.get("until", {})
	_eq("runner until unmet met", bool(unmet_until.get("met", true)), false)
	_eq("runner until unmet at", int(unmet_until.get("at", 0)), -1)
	_eq("runner until unmet last", (unmet_until.get("last", []) as Array).size(), 1)

	# A malformed "until" is reported and ignored, never silently waiting forever.
	var malformed: Array = _new_runner()
	_ok("runner until malformed start", malformed[0].start({"frames": 2,
		"until": {"sample": "test", "op": "~="}}))
	_run_frames(malformed[0], 10)
	var malformed_body: Dictionary = malformed[2][0].body
	_ok("runner until malformed reported", _has_row(malformed_body.results, "until[0]"),
		str(malformed_body.results))
	_eq("runner until malformed ignored", malformed_body.has("until"), false)

	# "delta": samples after the first become the differences against the previous one.
	var delta: Array = _new_runner()
	_ok("runner delta start", delta[0].start({"frames": 3, "samples": [0, 1, 2], "delta": true, "watch": ["test"]}))
	_run_frames(delta[0], 100)
	var delta_body: Dictionary = delta[2][0].body
	_eq("runner delta flag", bool(delta_body.get("delta", false)), true)
	var delta_samples: Array = delta_body.samples
	_eq("runner delta sample count", delta_samples.size(), 3)
	_ok("runner delta first full", not (delta_samples[0] as Dictionary).has("delta"), str(delta_samples[0]))
	_ok("runner delta later diff", (delta_samples[1] as Dictionary).has("delta"), str(delta_samples[1]))
	_ok("runner delta reports change", _has_row((delta_samples[1].delta as Dictionary).get("differences", []),
		"/test/count"), str(delta_samples[1]))

	# Plan entries run on their frame; a malformed payload never reaches the handler.
	var planned: Array = _new_runner()
	FakeInput.calls.clear()
	_ok("runner plan start", planned[0].start({"frames": 2, "plan": [
		{"at": 0, "mark": {"n": 4}},
		{"at": 1, "mark": {"n": "bad"}},
		{"at": 9, "mark": {"n": 1}},
	]}))
	_run_frames(planned[0], 10)
	var planned_body: Dictionary = planned[2][0].body
	_eq("runner plan reached handler once", FakeInput.calls.size(), 1)
	_ok("runner plan result row", _has_row(planned_body.results, "\"n\": 4"), str(planned_body.results))
	_ok("runner plan malformed reported", _has_row(planned_body.results, "malformed"), str(planned_body.results))
	_ok("runner plan beyond frames reported", _has_row(planned_body.results, "never happens"),
		str(planned_body.results))

	# The watchdog frees a stalled runner and names the failure with a code.
	var stalled: Array = _new_runner()
	var stall_runner: StepRunner = stalled[0]
	_ok("runner watchdog start", stall_runner.start({"frames": 10}))
	stall_runner.on_idle()
	stall_runner._last_progress_at = stalled[1].now() - 5.0
	stall_runner.on_idle()
	_eq("runner watchdog emitted", (stalled[2] as Array).size(), 1)
	_eq("runner watchdog code", str(stalled[2][0].get("code", "")), "wedged")
	_eq("runner watchdog ok", bool(stalled[2][0].get("ok", true)), false)
	_ok("runner watchdog frees runner", not stall_runner.is_running())


# --- Support types ---

# Duck-typed stand-in for ProbeContext: Check.run only needs observe_keys() and collect().
class MapContext extends RefCounted:
	var data: Dictionary = {}

	func observe_keys() -> Array[String]:
		var out: Array[String] = []
		for key: Variant in data:
			out.append(str(key))
		return out

	func collect(p_watch: Array) -> Dictionary:
		var out: Dictionary = {}
		for raw: Variant in p_watch:
			out[str(raw)] = data.get(str(raw), null)
		return out
