@tool
extends GAC_ModelClient

## 模型客户端适配器。
##
## 负责把 GAC_ModelContext 翻译成具体 Provider 的 HTTP/SSE 请求，并把结果统一成
## GAC_ModelResponse。应用层不直接接触 Provider、HTTPRequest 或厂商 JSON。
##
## 兼容保留原有 UI 信号（new_stream_delta_received / new_chat_request_sending），
## 使 ChatHub / CurrentChatWindow 的流式渲染路径保持不变。


# --- Signals ---

signal get_model_list_request_started
signal get_model_list_request_succeeded(model_list: Array[String])
signal get_model_list_request_failed(error: String)

signal new_chat_request_sending
signal new_stream_delta_received(delta: GAC_LLMStreamDelta)
signal new_stream_chunk_received(chunk: Dictionary)


# --- Constants ---

const StreamRequest := preload("res://addons/godot_ai_chat/src/core/network/stream_request.gd")
const StreamMessageAssembler := preload("res://addons/godot_ai_chat/src/core/stream_message_assembler.gd")


# --- @onready Vars ---

@onready var _http_request_node: HTTPRequest = get_node_or_null("HTTPRequest")


# --- Public Vars ---

var current_provider: GAC_BaseLLMProvider = null
var current_stream_request: StreamRequest = null

var api_key: String = ""
var api_base_url: String = ""
var temperature: float = 0.7
var current_model_name: String = ""
var _request_model_name: String = ""

## 发起当前流式请求时所用的 Provider 实例。
## 解析必须使用发起请求的那个实例（其内部持有槽位映射、用量累计等流内状态）。
var streaming_provider: GAC_BaseLLMProvider = null


# --- Private Vars ---

# 当前绑定的会话路由 ID（由 GAC_SessionService 在新建/加载/删除会话时同步）
var _bound_session_id: String = ""


# --- Built-in Functions ---

func _ready() -> void:
	# 被编辑的场景实例不执行初始化（避免写入 HTTPRequest 节点属性）
	if GAC_ToolBox.is_in_edited_scene(self):
		return
	
	if _http_request_node != null:
		_http_request_node.timeout = 10.0


# --- Public Functions ---

func set_model_name(p_model_name: String) -> void:
	current_model_name = p_model_name


func get_current_model_name() -> String:
	return current_model_name


func supports_inline_tool_images() -> bool:
	return current_provider != null and current_provider.supports_inline_tool_images()


func set_conversation_session_id(p_session_id: String) -> void:
	_bound_session_id = p_session_id.strip_edges()
	GAC_BaseLLMProvider.set_conversation_session_id(p_session_id)


## 获取本客户端当前绑定的会话路由 ID（未绑定时返回空串）
func get_conversation_session_id() -> String:
	return _bound_session_id


## 从 API 端点获取模型列表。
func get_model_list() -> void:
	if not _update_provider_config():
		get_model_list_request_failed.emit("Invalid Provider Configuration")
		return
	
	if api_base_url.is_empty():
		get_model_list_request_failed.emit("Please Configure Plugin Settings!")
		return
	
	get_model_list_request_started.emit()
	
	if not current_provider.supports_model_list_api(api_base_url):
		get_model_list_request_succeeded.emit(current_provider.get_static_model_list())
		return
	
	if _http_request_node == null:
		get_model_list_request_failed.emit("HTTPRequest node is missing.")
		return
	
	var url: String = current_provider.get_request_url(api_base_url, "", api_key, false)
	var headers: PackedStringArray = current_provider.get_request_headers(api_key, false)
	
	if _http_request_node.request_completed.is_connected(_on_model_list_completed):
		_http_request_node.request_completed.disconnect(_on_model_list_completed)
	_http_request_node.request_completed.connect(_on_model_list_completed, CONNECT_ONE_SHOT)
	
	var err: Error = _http_request_node.request(url, headers, HTTPClient.METHOD_GET)
	if err != OK:
		get_model_list_request_failed.emit("Request failed: %s" % error_string(err))


## 兼容旧调用：主 Agent 只需要成功/失败字典。
func request_chat_async(p_messages: Array[GAC_ChatMessage]) -> Dictionary:
	var context := GAC_ModelContext.new()
	context.messages = p_messages
	var response: GAC_ModelResponse = await request_stream(context)
	return {"success": response.success, "error": response.error}


## 流式请求：增量通过信号发出，同时返回装配后的完整结果。
func request_stream(p_context: GAC_ModelContext) -> GAC_ModelResponse:
	if p_context == null:
		return GAC_ModelResponse.fail("Model context is null.", "config")
	
	if current_stream_request != null:
		cancel_stream()
		if is_inside_tree():
			await get_tree().process_frame
	
	if not _prepare_context(p_context):
		return GAC_ModelResponse.fail("Invalid Provider Configuration", "config")
	
	var model_name: String = _request_model_name if not _request_model_name.is_empty() else current_model_name
	if model_name.is_empty():
		return GAC_ModelResponse.fail("No model selected.", "config")
	
	var requires_gemini_schema: bool = current_provider.requires_gemini_tool_schema()
	var tools: Array = _build_tool_definitions(p_context, requires_gemini_schema)
	var body: Dictionary = current_provider.build_request_body(
		model_name, p_context.messages, temperature, true, tools)
	var url: String = current_provider.get_request_url(api_base_url, model_name, api_key, true)
	var headers: PackedStringArray = current_provider.get_request_headers(api_key, true)
	
	var timeout_s: int = p_context.timeout_s
	if timeout_s <= 0:
		timeout_s = GAC_ToolBox.get_plugin_settings().network_timeout
	
	streaming_provider = current_provider
	current_provider.reset_stream_state()
	
	current_stream_request = StreamRequest.new(
		current_provider,
		url,
		headers,
		body,
		GAC_TimeoutTracker.from_network_timeout(timeout_s)
	)
	var local_request_ref: StreamRequest = current_stream_request
	
	var assembler: StreamMessageAssembler = StreamMessageAssembler.new()
	assembler.begin()
	var usage_acc: Dictionary = {}
	
	local_request_ref.delta_received.connect(func(p_delta: GAC_LLMStreamDelta) -> void:
		assembler.apply(p_delta)
		if not p_delta.usage.is_empty():
			usage_acc = p_delta.usage.duplicate()
		_relay_stream_delta(p_delta)
	)
	local_request_ref.chunk_received.connect(_relay_stream_chunk)
	
	request_started.emit()
	new_chat_request_sending.emit()
	local_request_ref.start()
	
	while not local_request_ref.is_settled():
		local_request_ref.poll_watchdog()
		if local_request_ref.is_settled():
			break
		if is_inside_tree():
			await get_tree().process_frame
		else:
			OS.delay_msec(10)
	
	var error_msg: String = local_request_ref.get_error_message()
	var response := GAC_ModelResponse.new()
	response.status_code = local_request_ref.last_status_code
	response.retry_after_s = local_request_ref.last_retry_after_s
	
	if local_request_ref.is_cancelled():
		response.success = false
		response.error = error_msg if not error_msg.is_empty() else "Cancelled by User"
		response.error_kind = "cancelled"
	elif not error_msg.is_empty():
		response.success = false
		response.error = error_msg
		response.error_kind = "runtime"
	else:
		response.success = true
		response.message = assembler.take()
		response.usage = usage_acc
	
	local_request_ref.request_thread_cleanup()
	if current_stream_request == local_request_ref:
		_clear_current_stream_request()
	return response


## 非流式请求：用于上下文压缩等不需要流式增量的场景。
func request_once(p_context: GAC_ModelContext) -> GAC_ModelResponse:
	if p_context == null:
		return GAC_ModelResponse.fail("Model context is null.", "config")
	
	if not _prepare_context(p_context):
		return GAC_ModelResponse.fail("Invalid Provider Configuration", "config")
	
	var model_name: String = _request_model_name if not _request_model_name.is_empty() else current_model_name
	if model_name.is_empty():
		return GAC_ModelResponse.fail("No model selected.", "config")
	
	var provider: GAC_BaseLLMProvider = current_provider
	var tools: Array = _build_tool_definitions(p_context, provider.requires_gemini_tool_schema())
	var body_dict: Dictionary = provider.build_request_body(
		model_name, p_context.messages, temperature, false, tools)
	var body_json: String = GAC_ToolBox.stringify_json_safe(body_dict)
	var url: String = provider.get_request_url(api_base_url, model_name, api_key, false)
	var headers: PackedStringArray = provider.get_request_headers(api_key, false)
	
	var http_req: HTTPRequest = HTTPRequest.new()
	add_child(http_req)
	
	var settings: GAC_PluginSettingsConfig = GAC_ToolBox.get_plugin_settings()
	http_req.timeout = float(p_context.timeout_s if p_context.timeout_s > 0 else settings.network_timeout)
	
	var state: Dictionary = {"is_done": false}
	var response := GAC_ModelResponse.new()
	
	var on_completed := func(p_res: int, p_code: int, _p_headers: PackedStringArray, p_body: PackedByteArray) -> void:
		state.is_done = true
		response.status_code = p_code
		
		if p_res != HTTPRequest.RESULT_SUCCESS:
			response.success = false
			response.error_kind = "runtime"
			response.error = "Request failed (result: %d)" % p_res
			return
		
		if p_code != 200:
			response.success = false
			response.error_kind = "config" if (p_code >= 400 and p_code < 500) else "runtime"
			var err_detail: String = ""
			if not p_body.is_empty():
				err_detail = p_body.get_string_from_utf8().substr(0, 500)
			response.error = "HTTP Error (code: %d)" % p_code
			if not err_detail.is_empty():
				response.error += "\n" + err_detail
			return
		
		var parsed: Dictionary = provider.parse_non_stream_response(p_body)
		if parsed.has("error"):
			response.success = false
			response.error_kind = "config"
			response.error = "API Error: " + str(parsed.get("error", "Unknown"))
		else:
			response.success = true
			var msg := GAC_ChatMessage.new(GAC_ChatMessage.ROLE_ASSISTANT, String(parsed.get("content", "")))
			response.message = msg
	
	http_req.request_completed.connect(on_completed, CONNECT_ONE_SHOT)
	
	var err: Error = http_req.request(url, headers, HTTPClient.METHOD_POST, body_json)
	if err != OK:
		http_req.queue_free()
		return GAC_ModelResponse.fail("Request failed: %s" % error_string(err), "config")
	
	while not state.is_done:
		if is_inside_tree():
			await get_tree().process_frame
		else:
			OS.delay_msec(10)
	
	http_req.queue_free()
	return response


## 兼容旧调用：上下文压缩仍可继续按压缩配置请求。
func request_non_stream_async(p_messages: Array[GAC_ChatMessage], p_config: GAC_ContextCompressionConfig) -> Dictionary:
	if p_config == null:
		return {"success": false, "error": "Compression config is missing.", "error_kind": "config"}
	
	var config_error: String = p_config.validate()
	if not config_error.is_empty():
		return {"success": false, "error": config_error, "error_kind": "config"}
	
	var context := GAC_ModelContext.new()
	context.messages = p_messages
	context.provider_type = p_config.api_provider
	context.api_base_url = p_config.api_base_url
	context.api_key = p_config.api_key
	context.model_name = p_config.model_name
	context.temperature = p_config.temperature
	context.stream = false
	
	var response: GAC_ModelResponse = await request_once(context)
	return {
		"success": response.success,
		"error": response.error,
		"error_kind": response.error_kind,
		"content": response.message.content if response.message != null else "",
	}


# 取消当前流式请求。
func cancel_stream() -> void:
	if current_stream_request:
		current_stream_request.cancel()
		current_stream_request.request_thread_cleanup()
		_clear_current_stream_request()


# --- Private Functions ---

func _prepare_context(p_context: GAC_ModelContext) -> bool:
	var settings: GAC_PluginSettingsConfig = GAC_ToolBox.get_plugin_settings()
	var use_context_config: bool = not p_context.provider_type.is_empty() or not p_context.api_base_url.is_empty()
	
	if use_context_config:
		api_key = p_context.api_key
		api_base_url = p_context.api_base_url
		temperature = p_context.temperature
		_request_model_name = p_context.model_name if not p_context.model_name.is_empty() else current_model_name
		current_provider = GAC_ProviderFactory.create_provider(p_context.provider_type)
	else:
		api_key = settings.api_key
		api_base_url = settings.api_base_url
		temperature = settings.temperature
		_request_model_name = p_context.model_name if not p_context.model_name.is_empty() else current_model_name
		current_provider = GAC_ProviderFactory.create_provider(settings.api_provider)
	
	if current_provider == null:
		return false
	
	current_provider.set_active_model_name(_request_model_name)
	current_provider.set_active_base_url(api_base_url)
	# 请求级会话路由 ID 只注入到本次新建的 Provider 实例，不再改写全局静态值，
	# 避免一次请求（如 Skill Agent）的 ID 泄漏到后续其它请求
	current_provider.set_request_session_id(p_context.conversation_session_id)
	return true


func _build_tool_definitions(p_context: GAC_ModelContext, p_for_gemini: bool) -> Array:
	if p_context.tools.is_empty():
		return GAC_ToolRegistry.get_all_tool_definitions(p_for_gemini)
	
	var tool_dict: Dictionary = {}
	for tool: GAC_AiTool in p_context.tools:
		if tool != null and not tool.tool_name.is_empty():
			tool_dict[tool.tool_name] = tool
	return GAC_ToolRegistry.build_tool_definitions(tool_dict, p_for_gemini)


func _update_provider_config() -> bool:
	var settings: GAC_PluginSettingsConfig = GAC_ToolBox.get_plugin_settings()
	api_key = settings.api_key
	api_base_url = settings.api_base_url
	temperature = settings.temperature
	
	current_provider = GAC_ProviderFactory.create_provider(settings.api_provider)
	if current_provider != null:
		current_provider.set_active_model_name(_request_model_name)
		current_provider.set_active_base_url(api_base_url)
	return current_provider != null


func _clear_current_stream_request() -> void:
	if current_stream_request:
		if current_stream_request.delta_received.is_connected(_relay_stream_delta):
			current_stream_request.delta_received.disconnect(_relay_stream_delta)
		if current_stream_request.chunk_received.is_connected(_relay_stream_chunk):
			current_stream_request.chunk_received.disconnect(_relay_stream_chunk)
		current_stream_request = null
	
	streaming_provider = null


func _on_model_list_completed(p_result: int, p_response_code: int, _p_headers: PackedStringArray, p_body: PackedByteArray) -> void:
	if p_result != HTTPRequest.RESULT_SUCCESS or p_response_code != 200:
		get_model_list_request_failed.emit("HTTP Error %d" % p_response_code)
		return
	
	var list: Array[String] = current_provider.parse_model_list_response(p_body)
	if not list.is_empty():
		list.sort()
		get_model_list_request_succeeded.emit(list)
	else:
		get_model_list_request_failed.emit("No models found or invalid response format")


# 中继 StreamRequest 已解析好的 GAC_LLMStreamDelta 到 UI 信号与端口信号。
func _relay_stream_delta(p_delta: GAC_LLMStreamDelta) -> void:
	delta_received.emit(p_delta)
	new_stream_delta_received.emit(p_delta)


# 中继 StreamRequest 的原始流式数据块（兼容保留）。
func _relay_stream_chunk(p_chunk: Dictionary) -> void:
	new_stream_chunk_received.emit(p_chunk)
