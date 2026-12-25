extends GAC_EditorTool

# 在聊天会话的消息正文中搜索子串（大小写不敏感）。
# 只搜索 message.content，不搜 reasoning_content 与 tool_calls 入参；
# role 过滤可选，session 参数可把范围限定到单个会话。
# 不要用 read_file 直接读会话 .tres。


# --- Constants ---

const SessionContentReader := preload("res://addons/godot_ai_chat/src/helper/session_content_reader.gd")

const DEFAULT_LIMIT: int = 10
const MAX_LIMIT: int = 50
const DEFAULT_CONTEXT_CHARS: int = 60

const ALLOWED_ROLES: Array[String] = [
	GAC_ChatMessage.ROLE_USER,
	GAC_ChatMessage.ROLE_ASSISTANT,
	GAC_ChatMessage.ROLE_TOOL,
	GAC_ChatMessage.ROLE_SYSTEM,
]


# --- Built-in Functions ---

func _init() -> void:
	tool_name = "search_chat_sessions"
	tool_description = "Searches saved chat sessions for a case-insensitive substring and returns matching messages with a short context snippet. Only message content is searched (reasoning_content and tool-call arguments are not). Scope is all sessions, or one session when 'session' is given. Use this instead of read_file on chat_sessions/*.tres."


# --- Public Functions ---

func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"query": {
				"type": "string",
				"description": "Case-insensitive substring to find in message content."
			},
			"session": {
				"type": "string",
				"description": "Optional: restrict the search to this session file name (plain file name from list_chat_sessions)."
			},
			"role": {
				"type": "string",
				"enum": ["user", "assistant", "tool", "system"],
				"description": "Optional: only match messages with this role."
			},
			"limit": {
				"type": "integer",
				"minimum": 1,
				"maximum": MAX_LIMIT,
				"description": "Max matches to return. Default %d." % DEFAULT_LIMIT
			},
			"context_chars": {
				"type": "integer",
				"minimum": 0,
				"maximum": SessionContentReader.MAX_SNIPPET_CONTEXT,
				"description": "Characters of context kept on each side of the match. Default %d." % DEFAULT_CONTEXT_CHARS
			}
		},
		"required": ["query"]
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var query: String = str(p_args.get("query", ""))
	if query.strip_edges().is_empty():
		return GAC_ToolResult.fail("Error: Missing parameter: query (non-empty substring).")
	
	var role: String = str(p_args.get("role", "")).strip_edges().to_lower()
	if not role.is_empty() and not ALLOWED_ROLES.has(role):
		return GAC_ToolResult.fail("Error: role must be one of %s (got '%s')." % [", ".join(ALLOWED_ROLES), role])
	
	var limit: int = clampi(int(p_args.get("limit", DEFAULT_LIMIT)), 1, MAX_LIMIT)
	var context_chars: int = clampi(int(p_args.get("context_chars", DEFAULT_CONTEXT_CHARS)), 0, SessionContentReader.MAX_SNIPPET_CONTEXT)
	
	var session_names: Array[String] = []
	var session_filter: String = str(p_args.get("session", "")).strip_edges()
	if not session_filter.is_empty():
		var filter_path: String = SessionContentReader.resolve_session_path(session_filter)
		if filter_path.is_empty():
			return GAC_ToolResult.fail("Error: Invalid session name '%s'. Expected a plain file name from list_chat_sessions." % session_filter)
		if not FileAccess.file_exists(filter_path):
			return GAC_ToolResult.fail("Error: Session file not found: %s. Use list_chat_sessions to see available sessions." % filter_path.get_file())
		session_names.append(session_filter)
	else:
		session_names = SessionContentReader.list_session_names()
	
	if session_names.is_empty():
		return GAC_ToolResult.ok("No chat session files found in %s." % SessionContentReader.get_session_dir())
	
	var result := SessionContentReader.SearchResult.new()
	for session_name: String in session_names:
		var session: GAC_ChatSession = SessionContentReader.load_session(session_name)
		if session == null:
			result.failed_sessions.append(session_name)
			continue
		SessionContentReader.search_session(session, session_name, query, role, context_chars, limit, result)
	
	# 把实际搜索范围写进结果：让"没搜到"与"没搜到范围内"可区分，也暴露加载失败的盲区
	var scope: String = "searched %d session(s), %d message(s)" % [result.sessions_searched, result.scanned_messages]
	if not result.failed_sessions.is_empty():
		scope += "; %d session file(s) failed to load and were NOT searched: %s" % [result.failed_sessions.size(), ", ".join(result.failed_sessions)]
	
	if result.total_matches == 0:
		return GAC_ToolResult.ok('No message content matches "%s" (%s; only message content is searched — reasoning_content and tool-call arguments are not).' % [query, scope])
	
	var lines: PackedStringArray = PackedStringArray()
	if result.total_matches > limit:
		lines.append("[PARTIAL] %d of %d matches shown (limit=%d). More matches exist: raise limit or narrow the query." % [limit, result.total_matches, limit])
	else:
		lines.append("Found %d match(es)." % result.total_matches)
	lines.append("Scope: %s." % scope)
	lines.append("")
	lines.append_array(result.lines)
	return GAC_ToolResult.ok("\n".join(lines))
