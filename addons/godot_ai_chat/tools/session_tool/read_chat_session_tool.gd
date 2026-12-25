extends GAC_EditorTool

# 按消息索引窗口读取一个聊天会话。
# 单次返回受输出预算（SessionContentReader.READ_BUDGET_CHARS）限制，
# 被截断时结果首行写明 [PARTIAL] 与下一步的 start_index。
# detail=compact 只返回用户/助手正文（工具回执与推理内容压成省略提示）；
# detail=full 额外返回工具入参、工具回执与推理内容。
# 不要用 read_file 直接读会话 .tres。


# --- Constants ---

const SessionContentReader := preload("res://addons/godot_ai_chat/src/helper/session_content_reader.gd")


# --- Built-in Functions ---

func _init() -> void:
	tool_name = "read_chat_session"
	tool_description = "Reads messages of one saved chat session by 0-based message index window (use list_chat_sessions first to get the session file name and message count). Output is budgeted: when cut off, the first line starts with [PARTIAL] and names the start_index to continue from. detail='compact' returns user/assistant text only (tool results and reasoning shrink to omission markers); detail='full' also returns tool-call arguments, tool results and reasoning. Use this instead of read_file on chat_sessions/*.tres."


# --- Public Functions ---

func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"session": {
				"type": "string",
				"description": "Session file name from list_chat_sessions, e.g. 'chat_2026-12-24_20-09-29.tres'. Plain file name only; '.tres' may be omitted."
			},
			"start_index": {
				"type": "integer",
				"minimum": 0,
				"description": "0-based index of the first message to return. Default 0."
			},
			"message_count": {
				"type": "integer",
				"minimum": 0,
				"description": "How many messages to return from start_index. 0 = as many as fit the output budget. Default 0."
			},
			"detail": {
				"type": "string",
				"enum": ["compact", "full"],
				"description": "compact: user/assistant content only, tool results shrunk, reasoning omitted. full: also tool-call arguments, tool results and reasoning. Default compact."
			}
		},
		"required": ["session"]
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var session_name: String = str(p_args.get("session", "")).strip_edges()
	if session_name.is_empty():
		return GAC_ToolResult.fail("Error: Missing parameter: session. Use list_chat_sessions to get session file names.")
	
	var session_path: String = SessionContentReader.resolve_session_path(session_name)
	if session_path.is_empty():
		return GAC_ToolResult.fail("Error: Invalid session name '%s'. Expected a plain file name such as 'chat_2026-12-24_20-09-29.tres'." % session_name)
	if not FileAccess.file_exists(session_path):
		return GAC_ToolResult.fail("Error: Session file not found: %s. Use list_chat_sessions to see available sessions." % session_path.get_file())
	
	var session: GAC_ChatSession = SessionContentReader.load_session(session_name)
	if session == null:
		return GAC_ToolResult.fail("Error: '%s' is not a loadable GAC_ChatSession resource." % session_path.get_file())
	
	var detail: String = str(p_args.get("detail", SessionContentReader.DETAIL_COMPACT)).strip_edges().to_lower()
	if detail != SessionContentReader.DETAIL_COMPACT and detail != SessionContentReader.DETAIL_FULL:
		return GAC_ToolResult.fail("Error: detail must be 'compact' or 'full' (got '%s')." % detail)
	
	var start_index: int = maxi(int(p_args.get("start_index", 0)), 0)
	var message_count: int = maxi(int(p_args.get("message_count", 0)), 0)
	
	var total: int = session.messages.size()
	var header: String = SessionContentReader.format_session_header(session, session_path.get_file())
	if total == 0:
		return GAC_ToolResult.ok(header + "\nThis session contains 0 messages.")
	if start_index >= total:
		return GAC_ToolResult.fail("Error: start_index=%d is out of range: '%s' has %d messages (valid indices 0-%d)." % [start_index, session_path.get_file(), total, total - 1])
	
	var is_single: bool = detail == SessionContentReader.DETAIL_FULL and message_count == 1
	var window_end: int = total if message_count == 0 else mini(start_index + message_count, total)
	var blocks: PackedStringArray = PackedStringArray()
	var used_chars: int = header.length()
	var cursor: int = start_index
	var budget_reached: bool = false
	while cursor < window_end:
		var block: String = SessionContentReader.format_message_block(session.messages[cursor], cursor, detail, is_single)
		# 至少返回第一条：首条即使超出预算也返回（其内容本身已被单条上限截过）
		if not blocks.is_empty() and used_chars + block.length() > SessionContentReader.READ_BUDGET_CHARS:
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
