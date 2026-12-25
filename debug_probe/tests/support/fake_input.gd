extends RefCounted

# Test input handler for the plan key "mark": announces itself in a static list so the test can
# assert that apply_plan reached it (or did not), and returns a result row like a real capability.

# --- Public Vars ---

static var calls: Array[Dictionary] = []

# --- Public Functions ---

func keys() -> Array[String]:
	return ["mark"]


func schema() -> Dictionary:
	return {"mark": {
		"summary": "test input",
		"payload": {"object": {"n": "number"}, "optional": {"note": "string"}},
		"example": {"at": 0, "mark": {"n": 1}},
	}}


func apply(p_kind: String, p_payload: Variant, _p_context, p_index: int) -> Variant:
	calls.append({"kind": p_kind, "payload": p_payload, "at": p_index})
	return {"kind": "mark", "at": p_index, "n": int((p_payload as Dictionary).get("n", 0))}


func cleanup() -> void:
	pass
