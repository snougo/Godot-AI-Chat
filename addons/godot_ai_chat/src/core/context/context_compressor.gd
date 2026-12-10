extends RefCounted

# 上下文压缩器
# 当对话轮次超过设定阈值时，将旧对话送 LLM 进行摘要压缩。
# 保留第一轮原始对话 + 摘要内容，构造新的会话对象。


# --- Constants ---

# 摘要输入中，单个工具参数 / 单条工具返回的最大保留字符数
# 交接式总结需要还原关键参数与报错原文，因此放宽上限
const SUMMARY_TOOL_ARGS_LIMIT: int = 4000
const SUMMARY_TOOL_CONTENT_LIMIT: int = 3000


# --- Public Functions ---

# 执行上下文压缩
# [param p_history]: 原始对话历史
# [param p_model_client]: 模型端口（用于发送非流式摘要请求）
# [param p_config]: 压缩配置
# [return]: {"success": bool, "error": String, "error_kind": String, "new_history": GAC_ChatSession}
func compress_context(p_history: GAC_ChatSession, p_model_client: GAC_ModelClient, p_config: GAC_ContextCompressionConfig) -> Dictionary:
	if not p_history or not p_model_client or not p_config:
		return {"success": false, "error": "Invalid parameters.", "error_kind": "config"}
	
	# 1. 获取分组轮次
	var turns: Array = p_history.get_grouped_turns()
	
	if turns.size() < 2:
		return {"success": false, "error": "Not enough turns to compress (need at least 2).", "error_kind": "other"}
	
	# 2. 保留第一轮，格式化剩余轮次
	var first_turn: Array = turns[0]
	var conversation_text: String = _format_turns_for_summary(turns.slice(1))
	
	GAC_Logger.info("[ContextCompressor] Compressing %d turns into summary..." % (turns.size() - 1), "ContextCompressor")
	
	# 3. 构建摘要请求消息
	var summary_messages: Array[GAC_ChatMessage] = []
	summary_messages.append(GAC_ChatMessage.new(GAC_ChatMessage.ROLE_SYSTEM, p_config.summary_prompt))
	
	var user_prompt: String = "以下是需要总结的对话内容：\n\n---\n" + conversation_text + "\n---\n"
	summary_messages.append(GAC_ChatMessage.new(GAC_ChatMessage.ROLE_USER, user_prompt))
	
	# 4. 发送非流式摘要请求
	var model_context := GAC_ModelContext.new()
	model_context.messages = summary_messages
	model_context.provider_type = p_config.api_provider
	model_context.api_base_url = p_config.api_base_url
	model_context.api_key = p_config.api_key
	model_context.model_name = p_config.model_name
	model_context.temperature = p_config.temperature
	model_context.stream = false
	var result: GAC_ModelResponse = await p_model_client.request_once(model_context)
	
	if not result.success:
		return {
			"success": false,
			"error": String(result.error),
			"error_kind": result.error_kind
		}
	
	var summary_content: String = result.message.content.strip_edges() if result.message != null else ""
	if summary_content.is_empty():
		return {"success": false, "error": "Summary content is empty.", "error_kind": "runtime"}
	
	GAC_Logger.info("[ContextCompressor] Summary received (%d chars)." % summary_content.length(), "ContextCompressor")
	
	# 5. 构造新的对话历史
	var new_history: GAC_ChatSession = GAC_ChatSession.new()
	
	# 5.0 继承原会话的累计 Token 用量：
	# 压缩产生的是同一段对话的延续，若从零开始会让「会话累计」在压缩后突然归零
	new_history.set_token_usage(p_history.token_usage)
	
	# 5.1 深拷贝第一轮消息（确保新会话与旧会话数据独立）
	for raw_msg: GAC_ChatMessage in first_turn:
		var msg_copy: GAC_ChatMessage = raw_msg.duplicate(true) as GAC_ChatMessage
		if msg_copy:
			new_history.add_message(msg_copy)
		else:
			new_history.add_message(raw_msg)
	
	# 5.2 添加摘要作为 User 消息
	var summary_wrapper: String = summary_content
	new_history.add_user_message(summary_wrapper)
	
	return {"success": true, "new_history": new_history}


# --- Private Functions ---

# 将轮次数组格式化为可读文本（用于摘要请求的输入）
func _format_turns_for_summary(p_turns: Array) -> String:
	var lines: Array[String] = []
	
	for i in range(p_turns.size()):
		var turn: Array = p_turns[i]
		lines.append("--- Turn %d ---" % (i + 2))
		
		for msg: GAC_ChatMessage in turn:
			if msg.role == GAC_ChatMessage.ROLE_SYSTEM:
				continue
			
			var role_label: String = ""
			match msg.role:
				GAC_ChatMessage.ROLE_USER:
					role_label = "User"
				GAC_ChatMessage.ROLE_ASSISTANT:
					role_label = "Assistant"
				GAC_ChatMessage.ROLE_TOOL:
					role_label = "Tool(%s)" % msg.name
				_:
					role_label = msg.role
			
			match msg.role:
				GAC_ChatMessage.ROLE_ASSISTANT:
					if not msg.tool_calls.is_empty():
						if not msg.content.is_empty():
							lines.append("[%s]: %s" % [role_label, msg.content])
						for raw_call: Variant in msg.tool_calls:
							if not raw_call is Dictionary:
								continue
							var tc: Dictionary = raw_call
							var func_dict: Dictionary = tc.get("function", {})
							var func_name: String = String(func_dict.get("name", "unknown"))
							var args: String = String(func_dict.get("arguments", "{}"))
							if args.length() > SUMMARY_TOOL_ARGS_LIMIT:
								args = args.substr(0, SUMMARY_TOOL_ARGS_LIMIT) + "... (truncated)"
							lines.append("  → Called tool: %s(%s)" % [func_name, args])
					else:
						lines.append("[%s]: %s" % [role_label, msg.content])
				GAC_ChatMessage.ROLE_TOOL:
					var tool_content: String = msg.content
					if tool_content.length() > SUMMARY_TOOL_CONTENT_LIMIT:
						tool_content = tool_content.substr(0, SUMMARY_TOOL_CONTENT_LIMIT) + "\n... (truncated)"
					lines.append("[%s]: %s" % [role_label, tool_content])
				_:
					lines.append("[%s]: %s" % [role_label, msg.content])
		
		lines.append("")
	return "\n".join(lines)
