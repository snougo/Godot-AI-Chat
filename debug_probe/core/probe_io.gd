extends RefCounted

# Debugger transport: sends messages and builds the hello that advertises this build's
# capabilities. Nothing else in the game-side code needs to know the capture name.

# --- Public Vars ---

var capture: String = ""

# --- Built-in Functions ---

func _init(p_capture: String) -> void:
	capture = p_capture

# --- Public Functions ---

func send(p_message: String, p_body: Dictionary) -> void:
	EngineDebugger.send_message(capture + ":" + p_message, [JSON.stringify(p_body)])


# p_code names the failure for a caller that classifies errors by kind ("busy", "wedged") instead
# of by the wording of the message.
func reply(p_payload: Dictionary, p_ok: bool, p_body: Variant, p_code: String = "") -> void:
	var out: Dictionary = {"id": p_payload.get("id", 0), "ok": p_ok}
	if p_ok:
		out.result = p_body
	else:
		out.error = str(p_body)
		if not p_code.is_empty():
			out.code = p_code
	send("reply", out)


# The capability advertisement, generated from the registries so it can never drift from the
# implementation. The editor-side tool validates requests against it.
func hello(p_context, p_version: String, p_max_frames: int) -> Dictionary:
	return {
		"probe": true,
		"version": p_version,
		"inputs": p_context.input_keys(),
		"observes": p_context.observe_keys(),
		"units": p_context.units(),
		"limits": {"max_frames": p_max_frames},
		# What this build can do beyond the two key lists, the shape of every plan payload and
		# the shape of the step request itself: the editor validates against these instead of
		# carrying its own copy (which could only disagree with what this build actually runs).
		"features": p_context.features(),
		"schemas": p_context.schemas(),
		"step": p_context.step_schema(),
		"contract_errors": p_context.contract_errors,
		"physics_frames": p_context.physics_frames,
		"idle_frames": p_context.idle_frames,
	}
