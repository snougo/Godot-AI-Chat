class_name GAC_ToolCallSanitizer
extends RefCounted

## 工具调用清洗器。
##
## 清洗模型返回的伪工具调用（XML 包裹、未知工具名等），把误判文本抢救回 content。
## 不依赖全局 ToolRegistry：调用方必须传入本次请求允许的工具字典。


# --- Public Functions ---

## 清洗模型返回的伪工具调用：合法的保留，非法的抢救回 content。
## 对「工具名不在本次可用表里」这一类，额外在 content 末尾追加一条 [SYSTEM] 提示，
## 告知模型该工具不可用、并列出本次真正可用的工具，模型据此可自我纠正。
## [param p_msg]: 待清洗的助手消息（会被原地修改）
## [param p_valid_tools]: 本次请求允许的工具字典 { "tool_name": tool_instance }
## [return]: 是否发生过「未知工具名」抢救（调用方据此决定是否给模型一次重试机会）
static func salvage_and_clean_tool_calls(p_msg: GAC_ChatMessage, p_valid_tools: Dictionary) -> bool:
	var valid_calls: Array = []
	var salvaged_text: String = ""
	# 因「工具名不在可用表里」被抢救的工具名（去重，保持首次出现顺序）
	var unknown_tool_names: Array[String] = []
	
	for raw_call: Variant in p_msg.tool_calls:
		if not raw_call is Dictionary:
			continue
		var tc: Dictionary = raw_call
		
		var func_dict: Dictionary = tc.get("function", {})
		var raw_name: String = String(func_dict.get("name", ""))
		var args: String = String(func_dict.get("arguments", ""))
		
		# Step 1: 检测 XML 伪标签
		var extract_result: Dictionary = _extract_from_xml_wrapper(raw_name)
		var clean_name: String = String(extract_result.clean_name)
		
		# Step 2: 判断工具合法性
		var is_valid: bool = false
		if not clean_name.is_empty():
			if p_valid_tools.is_empty():
				# 没有工具表时保留清洗后的调用，避免把合法调用误删。
				is_valid = true
			else:
				is_valid = p_valid_tools.has(clean_name)
		
		if is_valid:
			func_dict["name"] = clean_name
			if String(tc.get("id", "")).is_empty():
				tc["id"] = "call_%d" % Time.get_ticks_msec()
			valid_calls.append(tc)
		else:
			GAC_Logger.warn("[ToolCallSanitizer] Salvaging pseudo tool call: \"%s\"" % raw_name)
			# 只有「名字合法但不在本次可用表里」才算未知工具；
			# 空名字 / XML 包裹解析不出名字的那类只是普通伪调用，不追加工具表提示
			if not clean_name.is_empty() and not p_valid_tools.is_empty() and not p_valid_tools.has(clean_name):
				if not unknown_tool_names.has(clean_name):
					unknown_tool_names.append(clean_name)
			if not salvaged_text.is_empty():
				salvaged_text += "\n"
			salvaged_text += _restore_text(raw_name, args)
	
	p_msg.tool_calls = valid_calls
	
	if not salvaged_text.is_empty():
		if not p_msg.content.ends_with("\n") and not p_msg.content.is_empty():
			p_msg.content += "\n"
		p_msg.content += salvaged_text
	
	if not unknown_tool_names.is_empty():
		if not p_msg.content.ends_with("\n") and not p_msg.content.is_empty():
			p_msg.content += "\n"
		p_msg.content += _build_unknown_tool_note(unknown_tool_names, p_valid_tools)
	
	return not unknown_tool_names.is_empty()


# --- Private Functions ---

static func _extract_from_xml_wrapper(p_raw_name: String) -> Dictionary:
	var result: Dictionary = {
		"clean_name": p_raw_name,
		"has_xml_wrapper": false
	}
	
	var open_patterns: Array[String] = ["<tool_call>", "<function_call>", "<function>"]
	for pattern: String in open_patterns:
		if p_raw_name.begins_with(pattern):
			result["has_xml_wrapper"] = true
			result["clean_name"] = p_raw_name.substr(pattern.length())
			break
	
	var close_patterns: Array[String] = ["</tool_call>", "</function_call>", "</function>"]
	for pattern: String in close_patterns:
		var current: String = String(result["clean_name"])
		if current.ends_with(pattern):
			result["has_xml_wrapper"] = true
			result["clean_name"] = current.left(-pattern.length())
			break
	
	result["clean_name"] = String(result["clean_name"]).strip_edges()
	return result


static func _restore_text(p_raw_name: String, p_args: String) -> String:
	var text: String = p_raw_name
	if not p_args.is_empty():
		if p_args.begins_with("{") or p_args.begins_with("["):
			var parsed: Variant = JSON.parse_string(p_args)
			if parsed != null:
				text += "\n" + JSON.stringify(parsed, "  ")
			else:
				text += "\n" + p_args
		else:
			if not p_args.begins_with("\n") and not p_args.begins_with(" "):
				text += " "
			text += p_args
	
	return text


# 构造「未知工具」提示文本：点名哪个工具不可用，并列出本次真正可用的工具
# [param p_unknown_names]: 本轮被抢救的未知工具名（已去重）
# [param p_valid_tools]: 本次请求允许的工具字典
# [return]: 形如 "[SYSTEM] Tool 'x' is NOT available ... Available tools: a, b, c." 的提示
static func _build_unknown_tool_note(p_unknown_names: Array[String], p_valid_tools: Dictionary) -> String:
	var available: Array[String] = []
	for raw_name: Variant in p_valid_tools.keys():
		available.append(String(raw_name))
	available.sort()
	
	var quoted: Array[String] = []
	for unknown_name: String in p_unknown_names:
		quoted.append("'%s'" % unknown_name)
	
	var note: String = "[SYSTEM] Tool %s is NOT available in this request — it is not in the tool definitions attached to this turn. " % ", ".join(PackedStringArray(quoted))
	note += "Do not call it again; if you need that capability, rely on the tools that are available. "
	if not available.is_empty():
		note += "Available tools: " + ", ".join(PackedStringArray(available)) + "."
	return note
