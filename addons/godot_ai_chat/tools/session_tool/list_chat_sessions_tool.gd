extends GAC_EditorTool

# 列出聊天会话存档（res://addons/godot_ai_chat/chat_sessions/*.tres）及紧凑摘要。
# 每个会话只返回一条摘要：消息数、轮数、token 用量、首条用户消息与末条消息预览，
# 用于先定位要看的会话，再配合 read_chat_session / search_chat_sessions 深入。
# 不要用 read_file 直接读会话 .tres（几千行且大部分是工具回执与二进制数据）。


# --- Constants ---

const SessionContentReader := preload("res://addons/godot_ai_chat/src/helper/session_content_reader.gd")

const DEFAULT_LIMIT: int = 20
const MAX_LIMIT: int = 100


# --- Built-in Functions ---

func _init() -> void:
	tool_name = "list_chat_sessions"
	tool_description = "Lists saved chat sessions in res://addons/godot_ai_chat/chat_sessions (newest first) with a compact summary of each: message count, turn count, token usage, first user message and last message preview. Use this instead of read_file on chat_sessions/*.tres (those files are huge and mostly tool output). Then use read_chat_session to read messages or search_chat_sessions to find a phrase."


# --- Public Functions ---

func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"limit": {
				"type": "integer",
				"minimum": 1,
				"maximum": MAX_LIMIT,
				"description": "Max sessions to list, newest first. Default %d." % DEFAULT_LIMIT
			},
			"offset": {
				"type": "integer",
				"minimum": 0,
				"description": "Skip this many newest sessions. Default 0."
			}
		}
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var limit: int = clampi(int(p_args.get("limit", DEFAULT_LIMIT)), 1, MAX_LIMIT)
	var offset: int = maxi(int(p_args.get("offset", 0)), 0)
	
	var session_names: Array[String] = SessionContentReader.list_session_names()
	var total: int = session_names.size()
	if total == 0:
		return GAC_ToolResult.ok("No chat session files found in %s." % SessionContentReader.get_session_dir())
	if offset >= total:
		return GAC_ToolResult.ok("offset=%d is beyond the last session: %d sessions exist (indices 0-%d, newest first)." % [offset, total, total - 1])
	
	var end_index: int = mini(offset + limit, total)
	var blocks: PackedStringArray = PackedStringArray()
	for index in range(offset, end_index):
		var summary: String = SessionContentReader.format_session_summary(session_names[index], index)
		if summary.is_empty():
			# 文件存在但不是可加载的会话资源，必须显式说明，避免被当成"空会话"
			summary = "[#%d] %s\n  (failed to load as a chat session — the file exists but is not a GAC_ChatSession resource)" % [index, session_names[index]]
		blocks.append(summary)
	
	var header: String
	if end_index < total:
		header = "[PARTIAL] Showing #%d-#%d of %d chat sessions (newest first). More: offset=%d" % [offset, end_index - 1, total, end_index]
	else:
		header = "Chat sessions: %d total (newest first), showing #%d-#%d." % [total, offset, end_index - 1]
	
	return GAC_ToolResult.ok(header + "\n\n" + "\n\n".join(blocks))
