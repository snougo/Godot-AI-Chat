extends RefCounted

# Test observer: reports both frame counters the context has completed, so an "until" test has a
# predictable value to wait for and a "sample" has something to diff.

# --- Public Functions ---

func key() -> String:
	return "test"


func collect(p_context) -> Variant:
	return {"count": p_context.physics_frames, "idle": p_context.idle_frames}
