class_name GAC_BaseLLMProvider
extends RefCounted

## LLM 服务提供商的基类
##
## 定义所有 LLM Provider 必须实现的接口，包括请求构建、响应解析与流式处理协议。
## 流式处理契约：
## 1. Provider 只把原始数据块翻译成协议无关的 GAC_LLMStreamDelta；
## 2. Provider 不修改 GAC_ChatMessage；
## 3. 数据落地由 StreamMessageAssembler 负责。


# --- Enums ---

## 流式响应解析协议类型
## [注] 历史上曾按本地/远程区分解析策略（LOCAL_SSE），接入层统一后已移除；
## 本地推理服务现在同样走 SSE。
enum StreamParserType {
	SSE,       # Server-Sent Events（OpenAI / Anthropic / Gemini ?alt=sse）
	JSON_LIST, # JSON Array Stream（Gemini 原生 streamGenerateContent）
}


# --- Static Vars ---

## 当前对话的会话标识（供需要会话级路由头的 Provider 读取）
static var _conversation_session_id: String = ""

## 已提示过「未登记视觉能力」的模型名（归一化后），避免多轮对话重复刷屏
static var _warned_non_vision_models: Dictionary = {}


# --- Private Vars ---

# 本次请求专属的会话路由 ID（由 GAC_ModelClient 在创建实例后注入；空串表示沿用全局默认）
var _request_session_id: String = ""


# --- Public Functions ---

## [必需] 返回该 Provider 使用的流式解析协议
func get_stream_parser_type() -> StreamParserType:
	return StreamParserType.SSE


## [可覆写] 开始新一轮流式接收前，重置 Provider 自身的流内状态
## 由消费端在一次请求发起前调用，用于清除上一轮残留的槽位映射等信息
func reset_stream_state() -> void:
	pass


## [必需] 解析一个流式数据块，返回协议无关的增量描述
##
## 实现约定：
## 1. 只读取 p_raw_chunk 与 Provider 自身的流内状态；
## 2. 禁止修改任何 GAC_ChatMessage；
## 3. 禁止生成 UI 语义（颜色、状态文案、界面提示）。
##
## [param p_raw_chunk]: 原始数据块（已由传输层切分并解析为 Dictionary）
## [return]: GAC_LLMStreamDelta 实例，无任何可提取内容时返回空增量
func parse_stream_chunk(p_raw_chunk: Dictionary) -> GAC_LLMStreamDelta:
	return GAC_LLMStreamDelta.new()


## [必需] 获取 HTTP 请求头
## [param p_api_key]: API 密钥
## [param p_stream]: 是否为流式请求
func get_request_headers(p_api_key: String, p_stream: bool) -> PackedStringArray:
	return []


## [必需] 获取请求的 URL
## [param p_base_url]: 基础 URL
## [param p_model_name]: 模型名称
## [param p_api_key]: API 密钥（部分接口可能需要）
## [param p_stream]: 是否为流式请求
func get_request_url(p_base_url: String, p_model_name: String, p_api_key: String, p_stream: bool) -> String:
	return ""


## [模板方法] 构建请求体 (Body)
## 子类请覆写 build_request_body_impl() 而非本方法，以自动获得：
## 1) 全局模型能力表查询（未登记为视觉能力的模型自动剥离图片，防止网关挂起）
## 2) 未来追加的通用预处理逻辑
## [param p_model_name]: 模型名称
## [param p_messages]: 消息历史列表
## [param p_temperature]: 温度参数
## [param p_stream]: 是否开启流式
## [param p_tool_definitions]: 工具定义列表
func build_request_body(p_model_name: String, p_messages: Array[GAC_ChatMessage], p_temperature: float, p_stream: bool, p_tool_definitions: Array = []) -> Dictionary:
	var request_messages: Array[GAC_ChatMessage] = _sanitize_messages(p_messages, p_model_name)
	return build_request_body_impl(p_model_name, request_messages, p_temperature, p_stream, p_tool_definitions)


## [子类覆写] 构建请求体 (Body) 的实际实现
## 子类必须覆写本方法而非 build_request_body，否则会绕过图片净化
func build_request_body_impl(p_model_name: String, p_messages: Array[GAC_ChatMessage], p_temperature: float, p_stream: bool, p_tool_definitions: Array = []) -> Dictionary:
	push_error("build_request_body_impl() not implemented by " + get_class())
	return {}


## [必需] 解析模型列表响应
## [param p_body_bytes]: 响应体原始字节
func parse_model_list_response(p_body_bytes: PackedByteArray) -> Array[String]:
	return []


## [必需] 解析非流式响应 (完整 Body)
## [param p_body_bytes]: 响应体原始字节
func parse_non_stream_response(p_body_bytes: PackedByteArray) -> Dictionary:
	return {}


## [可覆写] 当前 Provider 是否支持通过 API 端点获取模型列表
## [param p_base_url]: 当前配置的 API Base URL（用于运行时判断，如 DeepSeek 特判）
func supports_model_list_api(p_base_url: String) -> bool:
	return true


## [可覆写] 当前 Provider 是否支持将工具返回的图片直接嵌入 Tool 消息
## Gemini 原生支持 inline_data；OpenAI / Anthropic 需将图片转为独立 User 消息
func supports_inline_tool_images() -> bool:
	return false


## [可覆写] 工具定义是否需要转换为 Gemini 兼容格式（顶展 schema、type 大写）
##
## Gemini 的 functionDeclarations 不接受 OpenAI 的
## {"type":"function","function":{...}} 嵌套结构，调用方据此决定
## 是否经由 GAC_ToolRegistry.convert_schema_to_gemini() 转换。
func requires_gemini_tool_schema() -> bool:
	return false


## [可覆写] 告知 Provider 当前使用的模型名（供能力查询类方法使用）
##
## 用途：requires_gemini_tool_schema() / supports_inline_tool_images() 这类能力查询
## 发生在 build_request_body() / get_request_url() **之前**，此时 Provider 尚无机会
## 从请求参数获得模型名，混合协议 Provider 需要靠本方法提前得知目标模型。
## 单协议 Provider 无需覆写（默认空实现）。
func set_active_model_name(_p_model_name: String) -> void:
	pass


## [可覆写] 提前告知 Provider 当前使用的 Base URL（供能力查询类方法使用）
##
## 与 set_active_model_name() 同理：supports_inline_tool_images() 这类能力查询
## 发生在请求构造之前，此时 get_request_url() 尚未被调用。
## 兼容网关（如 Anthropic 兼容 Provider）需要 Base URL 才能判定端点是否官方，
## 故靠本方法提前注入配置态，使能力查询与请求顺序完全解耦。
## 单协议 Provider 无需覆写（默认空实现）。
func set_active_base_url(_p_base_url: String) -> void:
	pass


## [由 GAC_ModelClient 调用] 注入本次请求专属的会话路由 ID；空串表示沿用全局默认值
func set_request_session_id(p_session_id: String) -> void:
	_request_session_id = p_session_id.strip_edges()


## 解析本次请求实际生效的会话路由 ID：请求级覆盖优先，其次全局默认
func resolve_session_id() -> String:
	if not _request_session_id.is_empty():
		return _request_session_id
	return get_conversation_session_id()


## [可覆写] 返回静态内置模型列表（当 supports_model_list_api() 返回 false 时使用）
func get_static_model_list() -> Array[String]:
	return []


## 设置当前对话的会话 ID（供会话管理侧在新建/加载/分叉/删除会话时调用）
## [param p_session_id]: 会话标识；传空串表示清除
static func set_conversation_session_id(p_session_id: String) -> void:
	_conversation_session_id = p_session_id.strip_edges()


## 获取当前对话的会话 ID
static func get_conversation_session_id() -> String:
	return _conversation_session_id


# --- Private Functions ---

# 通用图片净化：查询全局模型能力表，未登记为视觉能力的模型剥离图片
# 必须在副本上操作！p_messages 元素与 GAC_ChatSession.messages 是同一引用，
# 原地 clear 会永久污染历史记录（Main Agent / Skill Agent / 上下文压缩均受影响）。
# [param p_messages]: 原始消息数组（不会被修改）
# [param p_model_name]: 目标模型名
# [return]: 净化后的消息数组（无图时返回原数组，零拷贝）
func _sanitize_messages(p_messages: Array[GAC_ChatMessage], p_model_name: String) -> Array[GAC_ChatMessage]:
	# 三态能力只查一次：开头的快速返回与末尾的警告分流共用结果，
	# 避免重复加载 .tres（get_table 用 CACHE_MODE_IGNORE，每次查询都是一次磁盘读取）
	var capability: Variant = GAC_ModelCapabilityTable.query_image_capability(p_model_name)
	if capability == true:
		return p_messages
	
	var has_image: bool = false
	var sanitized: Array[GAC_ChatMessage] = []
	
	for msg: GAC_ChatMessage in p_messages:
		if msg.images.is_empty():
			sanitized.append(msg)
			continue
		
		has_image = true
		var clean_msg: GAC_ChatMessage = msg.duplicate() as GAC_ChatMessage
		clean_msg.images = []
		if clean_msg.content.strip_edges().is_empty():
			clean_msg.content = "[Image attachment removed: model '%s' does not accept image input.]" % p_model_name
		sanitized.append(clean_msg)
	
	if has_image:
		var normalized: String = GAC_ModelCapabilityTable.normalize_model_name(p_model_name)
		
		# 去重：同一模型在多轮对话中只提示一次，避免刷屏
		if not _warned_non_vision_models.has(normalized):
			_warned_non_vision_models[normalized] = true
			
			if capability == null:
				GAC_Logger.warn("[GAC_ModelCapabilityTable] Model '%s' is not registered in the capability table, so images were removed from the request. Add it to model_capability_table.tres if this model accepts image input." % p_model_name)
			else:
				GAC_Logger.warn("[GAC_ModelCapabilityTable] Model '%s' is registered as text-only, so images were removed from the request. If it does support images, set supports_image = true for this entry in model_capability_table.tres." % p_model_name)
	
	return sanitized
