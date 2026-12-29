extends RefCounted

# 聊天会话内容读取器
#
# 从 res://addons/godot_ai_chat/chat_sessions/ 下的二进制 .res 会话存档中提取
# 可直接喂给模型的文本，供 read_chat_session / read_chat_tool_call /
# search_chat_sessions 三个工具共用。
#
# 分层压缩思路与 file_content_reader.gd 一致：
# 1. 预览（read_chat_session）按消息角色设正文上限，超出处就地标注被省略的字符数；
#    工具调用只保留名称与 tool call id，工具回执只留占位说明
# 2. 单次工具调用（read_chat_tool_call）不做内容裁剪，只受字符预算约束
# 3. 压缩只在超限时发生：未超限时输出保持原样（零噪音）


# --- Constants ---

# 解析依赖的会话存储工具（会话列表按最新在前排序）
const SessionStorage := preload("res://addons/godot_ai_chat/src/core/session/session_storage.gd")

# 搜索片段单侧上下文字符上限（search_chat_sessions 的 context_chars 上限）
const MAX_SNIPPET_CONTEXT: int = 300

# 单次 read_chat_session 预览返回的内容预算（约 6k tokens）
const PREVIEW_BUDGET_CHARS: int = 20000
# 预览档位：用户消息正文上限
const PREVIEW_USER_CHARS: int = 400
# 预览档位：助手消息正文上限
const PREVIEW_ASSISTANT_CHARS: int = 250

# 单次 read_chat_tool_call 返回的内容预算（约 6k tokens）
const TOOL_CALL_BUDGET_CHARS: int = 20000


# --- Inner Classes ---

# 搜索累积状态：跨会话搜索时由调用方持有，search_session() 向其追加结果
class SearchResult:
	var lines: PackedStringArray = PackedStringArray()
	# 命中总数；触发截断后不再精确（停在 limit + 1）
	var total_matches: int = 0
	var scanned_messages: int = 0
	var sessions_searched: int = 0
	var failed_sessions: Array[String] = []
	# 是否因达到 limit 提前结束扫描（此时 total_matches 不再精确）
	var is_truncated: bool = false


# --- Public Functions ---

# 会话存档目录
static func get_session_dir() -> String:
	return GAC_PluginPaths.SESSION_DIR


# 返回会话文件名列表（按文件名倒序 = 最新在前）
static func list_session_names() -> Array[String]:
	return SessionStorage.get_session_list()


# 将会话名解析为存档绝对路径
# [param p_session_name]: 会话文件名，允许省略 .res 扩展名
# [return]: 绝对路径；空串、含路径分隔符或 ".." 等非法名返回空字符串
static func resolve_session_path(p_session_name: String) -> String:
	var session_name: String = p_session_name.strip_edges()
	if session_name.is_empty():
		return ""
	if session_name.contains("/") or session_name.contains("\\") or session_name.contains(".."):
		return ""
	
	if not session_name.ends_with(GAC_PluginPaths.SESSION_EXT):
		session_name += GAC_PluginPaths.SESSION_EXT
	
	return get_session_dir().path_join(session_name)


# 加载会话资源
# [param p_session_name]: 会话文件名，允许省略扩展名（默认 .res）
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


# 单行会话头（文件名 / 消息数 / 轮数）
# [param p_session]: 会话对象
# [param p_session_name]: 用于展示的会话文件名
static func format_session_header(p_session: GAC_ChatSession, p_session_name: String) -> String:
	return "Session: %s | messages: %d | turns: %d" % [
		p_session_name,
		p_session.messages.size(),
		p_session.get_turn_count(),
	]


# 渲染单条消息的预览块
# 工具调用只保留名称与 tool call id；工具回执只留占位说明（不输出内容）
# [param p_msg]: 消息对象
# [param p_index]: 消息在会话内的 0 基索引
# [return]: 消息块文本
static func format_preview_message(p_msg: GAC_ChatMessage, p_index: int) -> String:
	var lines: PackedStringArray = PackedStringArray()
	lines.append("--- #%d %s ---" % [p_index, _format_preview_title(p_msg)])
	
	# 工具回执：内容剔除，只保留「有这条回执」的事实（id 在标题里，用于配对）
	if p_msg.role == GAC_ChatMessage.ROLE_TOOL:
		lines.append("(result stripped)")
		return "\n".join(lines)
	
	# 正文：超上限时截断并标注省略字符数
	if p_msg.content.strip_edges().is_empty():
		lines.append("(no content)")
	else:
		var content_cap: int = PREVIEW_ASSISTANT_CHARS if p_msg.role == GAC_ChatMessage.ROLE_ASSISTANT else PREVIEW_USER_CHARS
		lines.append(_truncate_text(p_msg.content, content_cap))
	
	# 图片：二进制数据不随文本返回，需显式说明，否则读起来像「没有图片」
	if not p_msg.images.is_empty():
		lines.append("[%d image(s) attached — binary, not included]" % p_msg.images.size())
	
	# 推理内容：预览不返回，只留占位
	if not p_msg.reasoning_content.is_empty():
		lines.append("[reasoning omitted]")
	
	# 工具调用：只留名称与 id（id 是 read_chat_tool_call 的定位依据）
	if not p_msg.tool_calls.is_empty():
		lines.append("tool_calls:")
		for raw_call: Variant in p_msg.tool_calls:
			lines.append("  - " + _format_tool_call_entry(raw_call))
	
	return "\n".join(lines)


# 按 tool_call_id 定位一次工具调用，渲染其完整内容（入参 + 回执）
# 入参不做裁剪；回执找不到时显式说明，不静默留空
# [param p_session]: 会话对象
# [param p_tool_call_id]: tool call id（来自 read_chat_session 预览）
# [return]: { "found": bool, "text": String, "tool_name": String, "anchor_index": int }
static func format_tool_call_text(p_session: GAC_ChatSession, p_tool_call_id: String) -> Dictionary:
	var anchor_index: int = -1
	var call_name: String = ""
	var call_arguments: String = ""
	
	for index in range(p_session.messages.size()):
		var msg: GAC_ChatMessage = p_session.messages[index]
		if msg.role != GAC_ChatMessage.ROLE_ASSISTANT:
			continue
		var matched: Dictionary = _find_tool_call_in_message(msg, p_tool_call_id)
		if matched.is_empty():
			continue
		anchor_index = index
		call_name = str(matched.get("name", "?"))
		call_arguments = str(matched.get("arguments", ""))
		break
	
	if anchor_index < 0:
		return {"found": false}
	
	var result_index: int = _find_tool_result_index(p_session, p_tool_call_id, anchor_index)
	
	var body: PackedStringArray = PackedStringArray()
	body.append("=== ARGUMENTS ===")
	body.append(_format_arguments(call_arguments))
	body.append("")
	if result_index >= 0:
		var result_msg: GAC_ChatMessage = p_session.messages[result_index]
		var result_title: String = "tool"
		if not result_msg.name.is_empty():
			result_title = "tool (%s)" % result_msg.name
		body.append("=== RESULT (#%d %s) ===" % [result_index, result_title])
		if result_msg.content.is_empty():
			body.append("(empty result)")
		else:
			body.append(result_msg.content)
	else:
		body.append("=== RESULT ===")
		body.append("(no matching tool result message — the call may have been interrupted before finishing)")
	
	return {
		"found": true,
		"text": "\n".join(body),
		"tool_name": call_name,
		"anchor_index": anchor_index,
	}


# 统计会话中工具调用（assistant 消息的 tool_calls）总数
# [param p_session]: 会话对象
static func count_tool_calls(p_session: GAC_ChatSession) -> int:
	var total: int = 0
	for msg: GAC_ChatMessage in p_session.messages:
		if msg.role == GAC_ChatMessage.ROLE_ASSISTANT:
			total += msg.tool_calls.size()
	
	return total


# 在单个会话的消息正文中搜索子串（大小写不敏感），把格式化后的命中块追加到 p_result
# 只搜索 message.content，不含 reasoning_content 与 tool_calls 入参
# 命中数达到 p_limit 后，再确认到「还有下一条命中」即停止，不再把全语料数完
# [param p_session]: 会话对象
# [param p_session_name]: 会话文件名（用于命中块标注）
# [param p_query]: 非空查询串
# [param p_role]: 角色过滤，空字符串表示不过滤
# [param p_context_chars]: 命中点前后保留的上下文长度
# [param p_limit]: 最多追加的命中条数
# [param p_result]: 跨会话累积的搜索结果
static func search_session(p_session: GAC_ChatSession, p_session_name: String, p_query: String, p_role: String, p_context_chars: int, p_limit: int, p_result: SearchResult) -> void:
	var query_length: int = p_query.length()
	
	p_result.sessions_searched += 1
	
	for index in range(p_session.messages.size()):
		var msg: GAC_ChatMessage = p_session.messages[index]
		p_result.scanned_messages += 1
		
		if not p_role.is_empty() and msg.role != p_role:
			continue
		if msg.content.is_empty():
			continue
		
		# findn：大小写不敏感查找，位置直接对应原文，免去整串 to_lower() 拷贝
		var cursor: int = msg.content.findn(p_query)
		while cursor != -1:
			p_result.total_matches += 1
			if p_result.lines.size() < p_limit:
				p_result.lines.append(_format_match_block(p_result.lines.size() + 1, p_session_name, index, msg, cursor, query_length, p_context_chars))
			else:
				# 已有 limit 条：只需知道「还有命中」，不必把全语料数完
				p_result.is_truncated = true
				return
			cursor = msg.content.findn(p_query, cursor + query_length)


# --- Private Functions ---

# 消息块标题里的角色描述（tool 附带工具名与 tool call id，assistant 附带模型名）
# [param p_msg]: 消息对象
static func _format_preview_title(p_msg: GAC_ChatMessage) -> String:
	match p_msg.role:
		GAC_ChatMessage.ROLE_ASSISTANT:
			var model_name: String = str(p_msg.metadata.get(GAC_ChatMessage.META_MODEL_NAME, ""))
			if not model_name.is_empty():
				return "assistant (model: %s)" % model_name
			return "assistant"
		GAC_ChatMessage.ROLE_TOOL:
			var tool_title: String = "tool"
			if not p_msg.name.is_empty():
				tool_title = "tool (%s)" % p_msg.name
			if not p_msg.tool_call_id.is_empty():
				tool_title += " id=%s" % p_msg.tool_call_id
			return tool_title
		_:
			return p_msg.role


# 把一条工具调用压成单行引用：工具名 + tool call id
# [param p_call]: tool_calls 数组中的一项
static func _format_tool_call_entry(p_call: Variant) -> String:
	if not (p_call is Dictionary):
		return "? (malformed tool call)"
	
	var call_dict: Dictionary = p_call
	var call_name: String = "?"
	var raw_function: Variant = call_dict.get("function")
	if raw_function is Dictionary:
		call_name = str((raw_function as Dictionary).get("name", "?"))
	
	var call_id: String = str(call_dict.get("id", ""))
	if call_id.is_empty():
		return call_name
	
	return "%s  id=%s" % [call_name, call_id]


# 在单条 assistant 消息中按 id 查找工具调用
# [param p_msg]: assistant 消息
# [param p_tool_call_id]: 目标 tool call id
# [return]: { "name": String, "arguments": String }；未命中返回空字典
static func _find_tool_call_in_message(p_msg: GAC_ChatMessage, p_tool_call_id: String) -> Dictionary:
	for raw_call: Variant in p_msg.tool_calls:
		if not (raw_call is Dictionary):
			continue
		var call_dict: Dictionary = raw_call
		if str(call_dict.get("id", "")) != p_tool_call_id:
			continue
		var call_name: String = "?"
		var call_arguments: String = ""
		var raw_function: Variant = call_dict.get("function")
		if raw_function is Dictionary:
			var function: Dictionary = raw_function
			call_name = str(function.get("name", "?"))
			call_arguments = str(function.get("arguments", ""))
		return {"name": call_name, "arguments": call_arguments}
	
	return {}


# 目标工具调用在其 assistant 消息的 tool_calls 数组中的位置
# [param p_msg]: assistant 消息
# [param p_tool_call_id]: 目标 tool call id
# [return]: 0 基位置；未命中返回 -1
static func _get_call_position(p_msg: GAC_ChatMessage, p_tool_call_id: String) -> int:
	for call_index in range(p_msg.tool_calls.size()):
		var raw_call: Variant = p_msg.tool_calls[call_index]
		if raw_call is Dictionary and str((raw_call as Dictionary).get("id", "")) == p_tool_call_id:
			return call_index
	
	return -1


# 查找工具回执消息的索引
# 先按 tool_call_id 精确匹配；旧存档未记录 tool_call_id 时，按同轮位置配对兜底
# [param p_session]: 会话对象
# [param p_tool_call_id]: 目标 tool call id
# [param p_anchor_index]: 发起该调用的 assistant 消息索引
# [return]: 回执消息索引；找不到返回 -1
static func _find_tool_result_index(p_session: GAC_ChatSession, p_tool_call_id: String, p_anchor_index: int) -> int:
	for index in range(p_anchor_index + 1, p_session.messages.size()):
		var msg: GAC_ChatMessage = p_session.messages[index]
		if msg.role == GAC_ChatMessage.ROLE_TOOL and msg.tool_call_id == p_tool_call_id:
			return index
	
	var call_position: int = _get_call_position(p_session.messages[p_anchor_index], p_tool_call_id)
	if call_position < 0:
		return -1
	
	# 兜底：只统计没有记录 tool_call_id 的连续 tool 消息，避免与已精确匹配的消息错位
	var position_in_round: int = 0
	var cursor: int = p_anchor_index + 1
	while cursor < p_session.messages.size():
		var msg: GAC_ChatMessage = p_session.messages[cursor]
		if msg.role != GAC_ChatMessage.ROLE_TOOL:
			break
		if msg.tool_call_id.is_empty():
			if position_in_round == call_position:
				return cursor
			position_in_round += 1
		cursor += 1
	
	return -1


# 展开工具调用入参：解析 JSON 后按「键: 值」输出，字符串保留真实换行
# 解析失败时原样输出并说明
# [param p_raw_args]: function.arguments 原始字符串
static func _format_arguments(p_raw_args: String) -> String:
	if p_raw_args.strip_edges().is_empty():
		return "(no arguments)"
	
	var parsed: Variant = JSON.parse_string(p_raw_args)
	if not (parsed is Dictionary):
		return "(arguments are not a valid JSON object — shown raw)\n" + p_raw_args
	
	var args: Dictionary = parsed
	if args.is_empty():
		return "(no arguments)"
	
	var lines: PackedStringArray = PackedStringArray()
	for key: Variant in args.keys():
		lines.append_array(_format_argument_entry(str(key), args[key]))
	
	return "\n".join(lines)


# 渲染单个入参键值对
# 多行字符串用 <<< >>> 包裹（保留真实换行，便于直接阅读改动内容）
# [param p_key]: 参数名
# [param p_value]: 参数值
static func _format_argument_entry(p_key: String, p_value: Variant) -> PackedStringArray:
	var lines: PackedStringArray = PackedStringArray()
	if p_value is String:
		var text: String = p_value
		if text.contains("\n"):
			lines.append("%s:" % p_key)
			lines.append("<<<")
			lines.append(text)
			lines.append(">>>")
		else:
			lines.append("%s: %s" % [p_key, text])
		return lines
	
	lines.append("%s: %s" % [p_key, JSON.stringify(p_value)])
	return lines


# 文本超上限时截断，并在断点处标注被省略的字符数
# [param p_text]: 原始文本
# [param p_cap]: 字符上限
# [return]: 可能被截断的文本
static func _truncate_text(p_text: String, p_cap: int) -> String:
	if p_text.length() <= p_cap:
		return p_text
	
	return p_text.substr(0, p_cap) + "…(+%d chars omitted)" % (p_text.length() - p_cap)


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
	return "[%d] %s #%d %s\n    %s" % [p_number, p_session_name, p_index, _format_preview_title(p_msg), snippet]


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
