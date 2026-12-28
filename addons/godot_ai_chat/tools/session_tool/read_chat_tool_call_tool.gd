extends GAC_EditorTool

# 读取历史会话中某一次工具调用的完整内容：入参（展开为键值）+ 工具回执。
# 定位依据是 read_chat_session 预览里显示的 tool call id。
# 输出不做内容裁剪，只受总预算（SessionContentReader.TOOL_CALL_BUDGET_CHARS）限制；
# 被截断时结果首行写明 [PARTIAL] 与下一步的 char_offset。
# 不要用 read_file 直接读会话 .tres。


# --- Constants ---

const SessionContentReader := preload("res://addons/godot_ai_chat/src/helper/session_content_reader.gd")


# --- Built-in Functions ---

func _init() -> void:
	tool_name = "read_chat_tool_call"
	tool_description = "Reads one tool call from a saved chat session in full."


# --- Public Functions ---

func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"session": {
				"type": "string",
				"description": "Session file name in res://addons/godot_ai_chat/chat_sessions. Plain file name only; '.tres' may be omitted."
			},
			"tool_call_id": {
				"type": "string",
				"description": "Tool call ID shown by read_chat_session."
			},
			"char_offset": {
				"type": "integer",
				"minimum": 0,
				"description": "Character offset to continue from when a previous output was [PARTIAL]. Default 0."
			}
		},
		"required": ["session", "tool_call_id"]
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var session_name: String = str(p_args.get("session", "")).strip_edges()
	if session_name.is_empty():
		return GAC_ToolResult.fail("Error: Missing parameter: session. Use list_folder on %s to get session file names." % SessionContentReader.get_session_dir())
	
	var tool_call_id: String = str(p_args.get("tool_call_id", "")).strip_edges()
	if tool_call_id.is_empty():
		return GAC_ToolResult.fail("Error: Missing parameter: tool_call_id. Preview the session with read_chat_session to get the tool call IDs.")
	
	var session_path: String = SessionContentReader.resolve_session_path(session_name)
	if session_path.is_empty():
		return GAC_ToolResult.fail("Error: Invalid session name '%s'. Expected a plain file name such as 'chat_2026-12-24_20-09-29.tres'." % session_name)
	if not FileAccess.file_exists(session_path):
		return GAC_ToolResult.fail("Error: Session file not found: %s. Use list_folder on %s to see available sessions." % [session_path.get_file(), SessionContentReader.get_session_dir()])
	
	var session: GAC_ChatSession = SessionContentReader.load_session(session_name)
	if session == null:
		return GAC_ToolResult.fail("Error: '%s' is not a loadable GAC_ChatSession resource." % session_path.get_file())
	
	var call_info: Dictionary = SessionContentReader.format_tool_call_text(session, tool_call_id)
	if not bool(call_info.get("found", false)):
		return GAC_ToolResult.fail("Error: tool_call_id '%s' was not found in %s (this session has %d tool call(s)). Preview the session with read_chat_session to get valid IDs." % [
			tool_call_id,
			session_path.get_file(),
			SessionContentReader.count_tool_calls(session),
		])
	
	var full_text: String = str(call_info.get("text", ""))
	var char_offset: int = maxi(int(p_args.get("char_offset", 0)), 0)
	if char_offset >= full_text.length():
		return GAC_ToolResult.fail("Error: char_offset=%d is beyond the end of this tool call's text (%d chars)." % [char_offset, full_text.length()])
	
	var slice_end: int = mini(char_offset + SessionContentReader.TOOL_CALL_BUDGET_CHARS, full_text.length())
	var lines: PackedStringArray = PackedStringArray()
	
	# [PARTIAL] 放首行：不让模型把截断的片段当成完整调用
	if char_offset > 0 or slice_end < full_text.length():
		var notice: String = "[PARTIAL] chars %d-%d of %d." % [char_offset, slice_end - 1, full_text.length()]
		if slice_end < full_text.length():
			notice += " Continue: char_offset=%d" % slice_end
		lines.append(notice)
	
	lines.append("Session: %s | tool call: %s | id=%s | at message #%d" % [
		session_path.get_file(),
		str(call_info.get("tool_name", "?")),
		tool_call_id,
		int(call_info.get("anchor_index", -1)),
	])
	lines.append("")
	lines.append(full_text.substr(char_offset, slice_end - char_offset))
	
	return GAC_ToolResult.ok("\n".join(lines))
