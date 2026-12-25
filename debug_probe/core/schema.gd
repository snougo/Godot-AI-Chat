extends RefCounted

# Payload shape validation, shared by both sides of the protocol: the game side checks every plan
# payload before a capability sees it (a malformed payload becomes a result row instead of a
# silent no-op), and the editor side checks a request against the schemas the probe advertised.
#
# Descriptor language — deliberately tiny, because it has to survive JSON in both directions:
#   "any" | "null" | "bool" | "number" | "string" | "object" | "array"   a type name
#   {"enum": [...]}                       one of the listed values
#   {"array": <desc>}                     an array whose every item matches <desc>
#   {"object": {name: <desc>, ...},       an object: the listed names are required, the ones
#    "optional": {name: <desc>, ...}}     under "optional" may be absent, any other name is an
#                                         error
#   {"one_of": [<desc>, ...]}             any of the alternatives
#
# check() returns "" when the value matches, otherwise one readable line naming the first
# mismatch ("expected a string, got a number"). The message never quotes more than a short
# prefix of the offending value: a payload can hold a whole sample blob.

# --- Constants ---

const ARTICLES: Dictionary = {
	"any": "anything",
	"null": "null",
	"bool": "a bool",
	"number": "a number",
	"string": "a string",
	"object": "an object",
	"array": "an array",
}

const MAX_SHOWN_CHARS: int = 40

# --- Public Functions ---

static func check(p_value: Variant, p_desc: Variant) -> String:
	if p_desc == null:
		return ""
	if typeof(p_desc) == TYPE_STRING or typeof(p_desc) == TYPE_STRING_NAME:
		return _type_error(p_value, str(p_desc))
	if typeof(p_desc) != TYPE_DICTIONARY:
		return ""
	var desc: Dictionary = p_desc
	if desc.has("enum"):
		var allowed: Array = desc.enum
		if allowed.has(p_value):
			return ""
		return "expected one of %s, got %s" % [_list(allowed), show(p_value)]
	if desc.has("one_of"):
		var options: Array = desc.one_of
		for option: Variant in options:
			if check(p_value, option).is_empty():
				return ""
		var named: PackedStringArray = PackedStringArray()
		for option: Variant in options:
			named.append(describe(option))
		return "expected %s, got %s" % [" or ".join(named), show(p_value)]
	if desc.has("array"):
		if typeof(p_value) != TYPE_ARRAY:
			return "expected an array, got %s" % show(p_value)
		var items: Array = p_value
		for i: int in items.size():
			var item_error: String = check(items[i], desc.array)
			if not item_error.is_empty():
				return "[%d]: %s" % [i, item_error]
		return ""
	if desc.has("object"):
		if typeof(p_value) != TYPE_DICTIONARY:
			return "expected an object, got %s" % show(p_value)
		var required: Dictionary = desc.object
		var optional: Dictionary = desc.get("optional", {})
		var fields: Dictionary = p_value
		for name: Variant in required:
			if not fields.has(name):
				return "missing field '%s' (%s)" % [str(name), describe(required[name])]
			var required_error: String = check(fields[name], required[name])
			if not required_error.is_empty():
				return "%s: %s" % [str(name), required_error]
		for name: Variant in optional:
			if not fields.has(name):
				continue
			var optional_error: String = check(fields[name], optional[name])
			if not optional_error.is_empty():
				return "%s: %s" % [str(name), optional_error]
		var known: Array = required.keys()
		known.append_array(optional.keys())
		for name: Variant in fields:
			if not known.has(name):
				return "unknown field '%s' (expected: %s)" % [str(name), _join(known, "none")]
		return ""
	return ""


# Human-readable shape, for error messages and for anything that prints a schema to a caller.
static func describe(p_desc: Variant) -> String:
	if p_desc == null:
		return "anything"
	if typeof(p_desc) == TYPE_STRING or typeof(p_desc) == TYPE_STRING_NAME:
		return str(ARTICLES.get(str(p_desc), str(p_desc)))
	if typeof(p_desc) != TYPE_DICTIONARY:
		return "anything"
	var desc: Dictionary = p_desc
	if desc.has("enum"):
		return "one of %s" % _list(desc.enum)
	if desc.has("one_of"):
		var parts: PackedStringArray = PackedStringArray()
		for option: Variant in desc.one_of:
			parts.append(describe(option))
		return " or ".join(parts)
	if desc.has("array"):
		return "an array of %s" % describe(desc.array)
	if desc.has("object"):
		var required: Dictionary = desc.object
		var optional: Dictionary = desc.get("optional", {})
		var fields: PackedStringArray = PackedStringArray()
		for name: Variant in required:
			fields.append("%s: %s" % [str(name), describe(required[name])])
		for name: Variant in optional:
			fields.append("%s?: %s" % [str(name), describe(optional[name])])
		return "{%s}" % ", ".join(fields)
	return "anything"


# The value as an error message should name it: the type, plus a shortened rendering of scalars.
# Never the whole value: a malformed field may be a whole sample blob.
static func show(p_value: Variant) -> String:
	match typeof(p_value):
		TYPE_NIL:
			return "null"
		TYPE_BOOL:
			return "a bool (%s)" % str(p_value)
		TYPE_INT, TYPE_FLOAT:
			return "a number (%s)" % str(p_value)
		TYPE_STRING, TYPE_STRING_NAME:
			var text: String = str(p_value)
			if text.length() > MAX_SHOWN_CHARS:
				text = text.substr(0, MAX_SHOWN_CHARS - 3) + "..."
			return "a string (\"%s\")" % text
		TYPE_ARRAY:
			return "an array of %d items" % (p_value as Array).size()
		TYPE_DICTIONARY:
			return "an object"
	return "a %s" % type_string(typeof(p_value))


# The verdict for one plan entry's payload: "" when it matches, otherwise the result-row text.
static func payload_error(p_key: String, p_value: Variant, p_desc: Variant) -> String:
	var problem: String = check(p_value, p_desc)
	if problem.is_empty():
		return ""
	return "payload for '%s' is malformed: %s (expected %s)" % [p_key, problem, describe(p_desc)]

# --- Private Functions ---

static func _type_error(p_value: Variant, p_name: String) -> String:
	match p_name:
		"any":
			return ""
		"null":
			if typeof(p_value) == TYPE_NIL:
				return ""
		"bool":
			if typeof(p_value) == TYPE_BOOL:
				return ""
		"number":
			if typeof(p_value) == TYPE_INT or typeof(p_value) == TYPE_FLOAT:
				return ""
		"string":
			if typeof(p_value) == TYPE_STRING or typeof(p_value) == TYPE_STRING_NAME:
				return ""
		"object":
			if typeof(p_value) == TYPE_DICTIONARY:
				return ""
		"array":
			if typeof(p_value) == TYPE_ARRAY:
				return ""
		_:
			return "unknown schema type '%s'" % p_name
	return "expected %s, got %s" % [str(ARTICLES.get(p_name, p_name)), show(p_value)]


static func _list(p_values: Array) -> String:
	var parts: PackedStringArray = PackedStringArray()
	for raw: Variant in p_values:
		if typeof(raw) == TYPE_STRING or typeof(raw) == TYPE_STRING_NAME:
			parts.append("\"%s\"" % str(raw))
			continue
		parts.append(str(raw))
	return ", ".join(parts)


static func _join(p_values: Array, p_empty: String) -> String:
	if p_values.is_empty():
		return p_empty
	var parts: PackedStringArray = PackedStringArray()
	for raw: Variant in p_values:
		parts.append(str(raw))
	return ", ".join(parts)
