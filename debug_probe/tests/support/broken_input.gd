extends RefCounted

# Test capability that deliberately violates the contract: it has keys() and apply() but no
# schema(). The contract self-check must name it in the hello instead of aborting startup.

# --- Public Functions ---

func keys() -> Array[String]:
	return ["broken"]


func apply(_p_kind: String, _p_payload: Variant, _p_context, _p_index: int) -> Variant:
	return null
