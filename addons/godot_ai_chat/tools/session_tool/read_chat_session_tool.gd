extends GAC_EditorTool

# 预览一份聊天会话：按消息索引顺序返回对话概览。
# 工具调用只保留名称与 tool call id，工具回执只留占位说明（不输出内容）；
# tool call id 可直接交给 read_chat_tool_call 读取该次调用的完整内容。
# 单次返回受输出预算（SessionContentReader.PREVIEW_BUDGET_CHARS）限制，
# 被截断时结果写明 [PARTIAL] 与下一步的 start_index。
# 不要用 read_file 直接读会话 .tres。


# --- Constants ---

const SessionContentReader := preload("res://addons/godot_ai_chat/src/helper/session_content_reader.gd")


# --- Built-in Functions ---

func _init() -> void:
	tool_name = "read_chat_session"
	tool_description = "Previews a saved chat session message by message."


# --- Public Functions ---

func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"session": {
				"type": "string",
				"description": "Session file name in res://addons/godot_ai_chat/chat_sessions. Plain file name only; '.tres' may be omitted."
			},
			"start_index": {
				"type": "integer",
				"minimum": 0,
				"description": "0-based index of the first message to preview. Default 0."
			},
			"message_count": {
				"type": "integer",
				"minimum": 0,
				"description": "How many messages to preview from start_index. 0 = as many as fit the output budget. Default 0."
			}
		},
		"required": ["session"]
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var session_name: String = str(p_args.get("session", "")).strip_edges()
	if session_name.is_empty():
		return GAC_ToolResult.fail("Error: Missing parameter: session. Use list_folder on %s to get session file names." % SessionContentReader.get_session_dir())
	
	var session_path: String = SessionContentReader.resolve_session_path(session_name)
	if session_path.is_empty():
		return GAC_ToolResult.fail("Error: Invalid session name '%s'. Expected a plain file name such as 'chat_2026-12-24_20-09-29.tres'." % session_name)
	if not FileAccess.file_exists(session_path):
		return GAC_ToolResult.fail("Error: Session file not found: %s. Use list_folder on %s to see available sessions." % [session_path.get_file(), SessionContentReader.get_session_dir()])
	
	var session: GAC_ChatSession = SessionContentReader.load_session(session_name)
	if session == null:
		return GAC_ToolResult.fail("Error: '%s' is not a loadable GAC_ChatSession resource." % session_path.get_file())
	
	var start_index: int = maxi(int(p_args.get("start_index", 0)), 0)
	var message_count: int = maxi(int(p_args.get("message_count", 0)), 0)
	
	var total: int = session.messages.size()
	var header: String = SessionContentReader.format_session_header(session, session_path.get_file())
	if total == 0:
		return GAC_ToolResult.ok(header + "\nThis session contains 0 messages.")
	if start_index >= total:
		return GAC_ToolResult.fail("Error: start_index=%d is out of range: '%s' has %d messages (valid indices 0-%d)." % [start_index, session_path.get_file(), total, total - 1])
	
	var window_end: int = total if message_count == 0 else mini(start_index + message_count, total)
	var blocks: PackedStringArray = PackedStringArray()
	var used_chars: int = 0
	var cursor: int = start_index
	var budget_reached: bool = false
	
	while cursor < window_end:
		var block: String = SessionContentReader.format_preview_message(session.messages[cursor], cursor)
		# 至少返回第一条：首条即使超出预算也返回（其正文本身已被单条上限截过）
		if not blocks.is_empty() and used_chars + block.length() > SessionContentReader.PREVIEW_BUDGET_CHARS:
			budget_reached = true
			break
		blocks.append(block)
		used_chars += block.length() + 1
		cursor += 1
	
	if blocks.is_empty():
		return GAC_ToolResult.ok(header)
	
	var last_shown: int = cursor - 1
	var lines: PackedStringArray = PackedStringArray()
	
	lines.append(header)
	lines.append("[PREVIEW] Tool-call arguments and tool results are stripped — only tool names and tool call IDs remain. Read one tool call in full with read_chat_tool_call(session, tool_call_id).")
	
	if start_index > 0 or cursor < total:
		var notice: String = "[PARTIAL] Showing messages #%d-#%d of %d" % [start_index, last_shown, total]
		if budget_reached:
			notice += " (output budget reached)"
		elif cursor < total:
			notice += " (message_count=%d requested)" % message_count
		else:
			notice += " (requested window)"
		if cursor < total:
			notice += ". Continue: start_index=%d" % cursor
		lines.append(notice)
	
	lines.append("")
	lines.append_array(blocks)
	
	return GAC_ToolResult.ok("\n".join(lines))
