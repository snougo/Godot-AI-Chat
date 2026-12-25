extends RefCounted

# 聊天会话内容读取器
#
# 从 res://addons/godot_ai_chat/chat_sessions/ 下的 .tres 会话存档中提取
# 可直接喂给模型的文本，供 list_chat_sessions / read_chat_session /
# search_chat_sessions 三个工具共用。
#
# 分层压缩思路与 file_content_reader.gd 一致：
# 1. 单条消息内容按 detail 档位设字符上限，超出处就地标注被省略的字符数
# 2. 单次读取的总内容受 READ_BUDGET_CHARS 约束，截断处由工具写明续读参数
# 3. 压缩只在超限时发生：未超限时输出保持原样（零噪音）


# --- Constants ---

# 解析依赖的会话存储工具（会话列表按最新在前排序）
const SessionStorage := preload("res://addons/godot_ai_chat/src/core/session/session_storage.gd")

# 读取档位：紧凑 / 完整
const DETAIL_COMPACT: String = "compact"
const DETAIL_FULL: String = "full"

# 列表摘要中单条预览的字符上限
const LIST_PREVIEW_CHARS: int = 80

# 搜索片段单侧上下文字符上限（search_chat_sessions 的 context_chars 上限）
const MAX_SNIPPET_CONTEXT: int = 300

# 单次 read_chat_session 返回的内容预算（约 6k tokens）
const READ_BUDGET_CHARS: int = 20000

# compact 档位：普通消息正文上限
const COMPACT_CONTENT_CHARS: int = 600
# compact 档位：工具回执上限（文件内容等大段输出，默认压得更狠）
const COMPACT_TOOL_RESULT_CHARS: int = 200

# full 档位：窗口读取时单条消息正文上限
const FULL_CONTENT_CHARS: int = 4000
# full 档位：单独读取一条消息时，正文可用满整个输出预算
const FULL_SINGLE_CONTENT_CHARS: int = READ_BUDGET_CHARS
# full 档位：推理内容上限
const FULL_REASONING_CHARS: int = 1500
# full 档位：单条工具调用入参上限
const FULL_TOOL_ARGUMENTS_CHARS: int = 300


# --- Inner Classes ---

# 搜索累积状态：跨会话搜索时由调用方持有，search_session() 向其追加结果
class SearchResult:
	var lines: PackedStringArray = PackedStringArray()
	var total_matches: int = 0
	var scanned_messages: int = 0
	var sessions_searched: int = 0
	var failed_sessions: Array[String] = []


# --- Public Functions ---

# 会话存档目录
static func get_session_dir() -> String:
	return GAC_PluginPaths.SESSION_DIR


# 返回会话文件名列表（按文件名倒序 = 最新在前）
static func list_session_names() -> Array[String]:
	return SessionStorage.get_session_list()


# 将会话名解析为存档绝对路径
# [param p_session_name]: 会话文件名，允许省略 .tres 后缀
# [return]: 绝对路径；空串、含路径分隔符或 ".." 等非法名返回空字符串
static func resolve_session_path(p_session_name: String) -> String:
	var session_name: String = p_session_name.strip_edges()
	if session_name.is_empty():
		return ""
	if session_name.contains("/") or session_name.contains("\\") or session_name.contains(".."):
		return ""
	if not session_name.ends_with(".tres"):
		session_name += ".tres"
	
	return get_session_dir().path_join(session_name)


# 加载会话资源
# [param p_session_name]: 会话文件名，允许省略 .tres 后缀
# [return]: 会话对象；文件不存在或内容不是 GAC_ChatSession 时返回 null
static func load_session(p_session_name: String) -> GAC_ChatSession:
	var path: String = resolve_session_path(p_session_name)
	if path.is_empty() or not FileAccess.file_exists(path):
		return null
	
	# CACHE_MODE_IGNORE：读磁盘真相，避免命中可能已过期的资源缓存（与场景读取一致）
	var resource: Resource = ResourceLoader.load(path, "", ResourceLoader.CACHE_MODE_IGNORE)
	if resource is GAC_ChatSession:
		return resource
	
	return null


# 单行会话头（消息数 / 轮数 / token 用量）
# [param p_session]: 会话对象
# [param p_session_name]: 用于展示的会话文件名
static func format_session_header(p_session: GAC_ChatSession, p_session_name: String) -> String:
	return "Session: %s | messages: %d | turns: %d | %s" % [
		p_session_name,
		p_session.messages.size(),
		p_session.get_turn_count(),
		_format_token_usage(p_session.token_usage),
	]


# 生成会话列表摘要块
# 只给元信息 + 首条用户消息与末条消息的预览，不含消息正文全量
# [param p_session_name]: 会话文件名
# [param p_index]: 列表序号（最新为 0）
# [return]: 摘要文本；加载失败时返回空字符串
static func format_session_summary(p_session_name: String, p_index: int) -> String:
	var session: GAC_ChatSession = load_session(p_session_name)
	if session == null:
		return ""
	
	var lines: PackedStringArray = PackedStringArray()
	lines.append("[#%d] %s" % [p_index, p_session_name])
	
	var message_total: int = session.messages.size()
	lines.append("  messages: %d | turns: %d | %s" % [
		message_total,
		session.get_turn_count(),
		_format_token_usage(session.token_usage),
	])
	
	if message_total == 0:
		lines.append("  (empty session — 0 messages)")
		return "\n".join(lines)
	
	var first_user: GAC_ChatMessage = _find_first_message(session, GAC_ChatMessage.ROLE_USER)
	if first_user == null:
		lines.append("  first user: (none — this session has no user message)")
	else:
		lines.append("  first user: %s" % _format_preview(first_user.content))
	
	var last_msg: GAC_ChatMessage = session.messages[message_total - 1]
	var last_preview: String = _format_preview(last_msg.content)
	if last_msg.content.strip_edges().is_empty():
		last_preview = "(no content)"
	lines.append("  last: %s %s" % [_describe_message(last_msg), last_preview])
	
	return "\n".join(lines)


# 渲染单条消息块
# [param p_msg]: 消息对象
# [param p_index]: 消息在会话内的 0 基索引
# [param p_detail]: 读取档位 DETAIL_COMPACT / DETAIL_FULL
# [param p_is_single]: 本次请求是否只取这一条（full 档位下可动用整个输出预算）
# [return]: 消息块文本
static func format_message_block(p_msg: GAC_ChatMessage, p_index: int, p_detail: String, p_is_single: bool) -> String:
	var is_full: bool = p_detail == DETAIL_FULL
	var lines: PackedStringArray = PackedStringArray()
	lines.append("--- #%d %s ---" % [p_index, _format_message_title(p_msg)])
	
	# 正文：超上限时截断并标注省略字符数与取回方式
	if p_msg.content.strip_edges().is_empty():
		lines.append("(no content)")
	else:
		var content_cap: int = _content_cap_for(p_msg, p_detail, p_is_single)
		var content_remedy: String = _content_remedy(p_detail, p_is_single, p_index)
		lines.append(_cap_text(p_msg.content, content_cap, content_remedy))
	
	# 图片：二进制数据不随文本返回，需显式说明，否则读起来像"没有图片"
	if not p_msg.images.is_empty():
		lines.append("[%d image(s) attached — binary, not included]" % p_msg.images.size())
	
	# 推理内容
	if not p_msg.reasoning_content.is_empty():
		if is_full:
			var reasoning_remedy: String = ""
			if not p_is_single:
				reasoning_remedy = 'read this message alone (start_index=%d, message_count=1, detail="full") to get more reasoning' % p_index
			lines.append("reasoning: " + _cap_text(p_msg.reasoning_content, FULL_REASONING_CHARS, reasoning_remedy))
		else:
			lines.append('[reasoning omitted: %d chars — detail="full" to include]' % p_msg.reasoning_content.length())
	
	# 工具调用
	if not p_msg.tool_calls.is_empty():
		if is_full:
			lines.append("tool_calls (%d):" % p_msg.tool_calls.size())
			for raw_call: Variant in p_msg.tool_calls:
				lines.append("  - " + _format_tool_call(raw_call))
		else:
			lines.append("tool_calls: %d → %s" % [
				p_msg.tool_calls.size(),
				", ".join(_collect_tool_call_names(p_msg.tool_calls)),
			])
	
	return "\n".join(lines)


# 在单个会话的消息正文中搜索子串（大小写不敏感），把格式化后的命中块追加到 p_result
# 只搜索 message.content，不含 reasoning_content 与 tool_calls 入参
# [param p_session]: 会话对象
# [param p_session_name]: 会话文件名（用于命中块标注）
# [param p_query]: 非空查询串
# [param p_role]: 角色过滤，空字符串表示不过滤
# [param p_context_chars]: 命中点前后保留的上下文长度
# [param p_limit]: 全局最多追加的命中条数（超过后只累加计数）
# [param p_result]: 跨会话累积的搜索结果
static func search_session(p_session: GAC_ChatSession, p_session_name: String, p_query: String, p_role: String, p_context_chars: int, p_limit: int, p_result: SearchResult) -> void:
	var lower_query: String = p_query.to_lower()
	var query_length: int = lower_query.length()
	
	p_result.sessions_searched += 1
	
	for index in range(p_session.messages.size()):
		var msg: GAC_ChatMessage = p_session.messages[index]
		p_result.scanned_messages += 1
		
		if not p_role.is_empty() and msg.role != p_role:
			continue
		if msg.content.is_empty():
			continue
		
		var lower_content: String = msg.content.to_lower()
		var cursor: int = lower_content.find(lower_query)
		while cursor != -1:
			p_result.total_matches += 1
			if p_result.lines.size() < p_limit:
				var number: int = p_result.lines.size() + 1
				p_result.lines.append(_format_match_block(number, p_session_name, index, msg, cursor, query_length, p_context_chars))
			cursor = lower_content.find(lower_query, cursor + query_length)


# --- Private Functions ---

# token 用量格式化为单段文本
# [param p_usage]: { "prompt": int, "completion": int, "total": int }
static func _format_token_usage(p_usage: Dictionary) -> String:
	return "tokens: %d (prompt %d / completion %d)" % [
		int(p_usage.get("total", 0)),
		int(p_usage.get("prompt", 0)),
		int(p_usage.get("completion", 0)),
	]


# 查找第一条指定角色的消息
# [param p_session]: 会话对象
# [param p_role]: 角色
# [return]: 命中的消息对象；没有则返回 null
static func _find_first_message(p_session: GAC_ChatSession, p_role: String) -> GAC_ChatMessage:
	for msg: GAC_ChatMessage in p_session.messages:
		if msg.role == p_role:
			return msg
	
	return null


# 生成单行预览（压平换行；超上限时带省略字符数）
# [param p_text]: 原始文本
# [return]: 带双引号的预览文本
static func _format_preview(p_text: String) -> String:
	var flat: String = p_text.replace("\r", " ").replace("\n", " ").strip_edges()
	if flat.is_empty():
		return "\"\""
	if flat.length() <= LIST_PREVIEW_CHARS:
		return "\"%s\"" % flat
	
	return "\"%s…\" (+%d chars)" % [flat.substr(0, LIST_PREVIEW_CHARS), flat.length() - LIST_PREVIEW_CHARS]


# 消息在列表摘要里的角色描述（助手带工具调用时附带数量）
# [param p_msg]: 消息对象
static func _describe_message(p_msg: GAC_ChatMessage) -> String:
	if p_msg.role == GAC_ChatMessage.ROLE_ASSISTANT and not p_msg.tool_calls.is_empty():
		return "assistant (tool_calls: %d)" % p_msg.tool_calls.size()
	
	return _format_message_title(p_msg)


# 消息块标题里的角色描述
# [param p_msg]: 消息对象
static func _format_message_title(p_msg: GAC_ChatMessage) -> String:
	match p_msg.role:
		GAC_ChatMessage.ROLE_ASSISTANT:
			var model_name: String = str(p_msg.metadata.get(GAC_ChatMessage.META_MODEL_NAME, ""))
			if not model_name.is_empty():
				return "assistant (model: %s)" % model_name
			return "assistant"
		GAC_ChatMessage.ROLE_TOOL:
			if not p_msg.name.is_empty():
				return "tool (%s)" % p_msg.name
			return "tool"
		_:
			return p_msg.role


# 该消息在当前档位下的正文上限
# [param p_msg]: 消息对象
# [param p_detail]: 读取档位
# [param p_is_single]: 是否单条读取
static func _content_cap_for(p_msg: GAC_ChatMessage, p_detail: String, p_is_single: bool) -> int:
	if p_detail != DETAIL_FULL:
		if p_msg.role == GAC_ChatMessage.ROLE_TOOL:
			return COMPACT_TOOL_RESULT_CHARS
		return COMPACT_CONTENT_CHARS
	if p_is_single:
		return FULL_SINGLE_CONTENT_CHARS
	
	return FULL_CONTENT_CHARS


# 正文被截断时的补救方式说明（接在省略标记后面）
# [param p_detail]: 读取档位
# [param p_is_single]: 是否单条读取
# [param p_index]: 消息索引
static func _content_remedy(p_detail: String, p_is_single: bool, p_index: int) -> String:
	if p_detail != DETAIL_FULL:
		return 'read this message alone with detail="full" (start_index=%d, message_count=1)' % p_index
	if p_is_single:
		return ""
	
	return 'read this message alone with start_index=%d, message_count=1, detail="full"' % p_index


# 文本超上限时截断，并在断点处标注被省略的字符数与取回方式
# [param p_text]: 原始文本
# [param p_cap]: 字符上限
# [param p_remedy]: 补救方式说明；空字符串时省略该部分
# [return]: 可能被截断的文本
static func _cap_text(p_text: String, p_cap: int, p_remedy: String) -> String:
	if p_text.length() <= p_cap:
		return p_text
	
	var omitted: int = p_text.length() - p_cap
	if p_remedy.is_empty():
		return p_text.substr(0, p_cap) + "\n…(+%d chars omitted)" % omitted
	
	return p_text.substr(0, p_cap) + "\n…(+%d chars omitted — %s)" % [omitted, p_remedy]


# 收集工具调用的名称列表（供 compact 档位展示）
# [param p_calls]: tool_calls 数组
# [return]: 名称列表；结构异常时以 "?" 占位
static func _collect_tool_call_names(p_calls: Array) -> PackedStringArray:
	var names: PackedStringArray = PackedStringArray()
	for raw_call: Variant in p_calls:
		if raw_call is Dictionary:
			var raw_function: Variant = (raw_call as Dictionary).get("function")
			if raw_function is Dictionary:
				names.append(str((raw_function as Dictionary).get("name", "?")))
				continue
		names.append("?")
	
	return names


# 单个工具调用格式化为 "name(args)"，入参过长时截断
# [param p_call]: tool_calls 数组中的一项
static func _format_tool_call(p_call: Variant) -> String:
	if not (p_call is Dictionary):
		return str(p_call)
	
	var raw_function: Variant = (p_call as Dictionary).get("function")
	if not (raw_function is Dictionary):
		return str(p_call)
	
	var function: Dictionary = raw_function
	var call_name: String = str(function.get("name", "?"))
	var args_text: String = str(function.get("arguments", ""))
	if args_text.is_empty():
		return "%s()" % call_name
	
	var flat_args: String = args_text.replace("\r", " ").replace("\n", " ")
	if flat_args.length() > FULL_TOOL_ARGUMENTS_CHARS:
		var omitted: int = flat_args.length() - FULL_TOOL_ARGUMENTS_CHARS
		return "%s(%s…(+%d chars))" % [call_name, flat_args.substr(0, FULL_TOOL_ARGUMENTS_CHARS), omitted]
	
	return "%s(%s)" % [call_name, flat_args]


# 格式化一条命中记录
# [param p_number]: 命中序号（1 起）
# [param p_session_name]: 会话文件名
# [param p_index]: 消息索引
# [param p_msg]: 消息对象
# [param p_match_start]: 命中起点（原始正文中的字符偏移）
# [param p_match_length]: 命中长度
# [param p_context_chars]: 上下文长度
static func _format_match_block(p_number: int, p_session_name: String, p_index: int, p_msg: GAC_ChatMessage, p_match_start: int, p_match_length: int, p_context_chars: int) -> String:
	var snippet: String = _format_match_snippet(p_msg.content, p_match_start, p_match_length, p_context_chars)
	return "[%d] %s #%d %s\n    %s" % [p_number, p_session_name, p_index, _format_message_title(p_msg), snippet]


# 截取命中点附近的单行片段（两端按需补省略号）
# [param p_content]: 消息正文
# [param p_match_start]: 命中起点
# [param p_match_length]: 命中长度
# [param p_context_chars]: 上下文长度
static func _format_match_snippet(p_content: String, p_match_start: int, p_match_length: int, p_context_chars: int) -> String:
	var from_pos: int = maxi(0, p_match_start - p_context_chars)
	var to_pos: int = mini(p_content.length(), p_match_start + p_match_length + p_context_chars)
	var snippet: String = p_content.substr(from_pos, to_pos - from_pos)
	
	snippet = snippet.replace("\r", " ").replace("\n", " ")
	
	if from_pos > 0:
		snippet = "…" + snippet
	if to_pos < p_content.length():
		snippet += "…"
	
	return snippet
