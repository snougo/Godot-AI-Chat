extends GAC_EditorTool

# 网页抓取工具（Tavily Extract API 版）
#
# 调用 POST https://api.tavily.com/extract 抓取并提取网页正文，直接返回 Markdown。
# 支持 JavaScript 渲染页面、表格与嵌入内容，不依赖本地 HTML 解析器。
# 使用插件设置中的 Tavily API Key；与 search_web 共用每月的免费 credits。


# --- Constants ---

const EXTRACT_HOST: String = "api.tavily.com"
const EXTRACT_PORT: int = 443
const EXTRACT_PATH: String = "/extract"

# 分阶段超时（秒）
const CONNECT_TIMEOUT: float = 10.0
# 需大于 Tavily 服务端的提取超时（basic 默认 10 秒 / advanced 默认 30 秒）
const HEADER_TIMEOUT: float = 45.0
const BODY_TIMEOUT: float = 20.0

const MAX_RETRIES: int = 1
const RETRY_BASE_DELAY: float = 0.4

# 响应体大小上限（字节）
const MAX_RESPONSE_BYTES: int = 6 * 1024 * 1024

# 错误详情最大字符数
const MAX_ERROR_DETAIL_CHARS: int = 500

# 错误响应体中优先取用的消息键（按优先级）
const ERROR_MESSAGE_KEYS: Array[String] = ["detail", "error", "message", "msg"]

# 错误消息中最多聚合的数组项数（422 校验错误会返回多条）
const MAX_ERROR_ITEMS: int = 3

# 提取深度白名单与默认值
# basic = 每 5 个成功 URL 收 1 credit，advanced = 每 5 个成功 URL 收 2 credits
const EXTRACT_DEPTHS: Array[String] = ["basic", "advanced"]
const DEFAULT_EXTRACT_DEPTH: String = "basic"

# 每源返回的相关片段数（仅 query 非空时生效）
const DEFAULT_CHUNKS_PER_SOURCE: int = 3
const MAX_CHUNKS_PER_SOURCE: int = 5

const DEFAULT_MAX_LENGTH: int = 5000

# 相同请求的结果缓存时长（秒）与条目数上限：避免重复消耗 credit
const CACHE_TTL_SEC: float = 300.0
const CACHE_MAX_ENTRIES: int = 8
const CACHE_ENTRY_MAX_CHARS: int = 512 * 1024


# --- Private Vars ---

# 提取结果缓存：{ "url|depth|query|chunks": {"time": float, "data": String} }
static var _extract_cache: Dictionary = {}


# --- Built-in Functions ---

func _init() -> void:
	tool_name = "tavily_fetch_web_content"
	tool_description = "Preferred web fetch tool. Extracts a page's main content as Markdown; handles JavaScript-rendered pages, tables and embedded content. Try it first; if it fails or returns little content, fall back to fetch_web_content."


# --- Public Functions ---

func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"url": {
				"type": "string",
				"description": "The URL of the web page to fetch."
			},
			"extract_depth": {
				"type": "string",
				"enum": EXTRACT_DEPTHS,
				"description": "Extraction depth. 'basic' (default) is fast and cheap. 'advanced' retrieves more data, including tables and embedded content, with higher success on JavaScript-rendered or complex pages, but costs more credits and may be slower.",
				"default": DEFAULT_EXTRACT_DEPTH
			},
			"query": {
				"type": "string",
				"description": "Optional user intent used to rerank and trim extracted content chunks by relevance. When provided, only the most relevant chunks (up to chunks_per_source) are returned."
			},
			"chunks_per_source": {
				"type": "integer",
				"description": "Maximum number of relevant chunks (about 800 characters each) returned per source when 'query' is provided. Range 1-5. Default: 3.",
				"default": DEFAULT_CHUNKS_PER_SOURCE
			},
			"max_length": {
				"type": "integer",
				"description": "Maximum character length of the returned text. Default: 5000.",
				"default": DEFAULT_MAX_LENGTH
			}
		},
		"required": ["url"]
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var url: String = str(p_args.get("url", "")).strip_edges()
	if url.is_empty():
		return GAC_ToolResult.fail("Error: URL cannot be empty.")
	if not url.begins_with("http://") and not url.begins_with("https://"):
		url = "https://" + url
	
	var settings: GAC_PluginSettingsConfig = GAC_ToolBox.get_plugin_settings()
	var api_key: String = settings.tavily_api_key.strip_edges()
	if api_key.is_empty():
		return GAC_ToolResult.fail("Error: Tavily API Key is not configured. Please set it in the plugin settings.")
	
	var extract_depth: String = _parse_extract_depth(p_args)
	var query: String = str(p_args.get("query", "")).strip_edges()
	var chunks_per_source: int = _parse_chunks_per_source(p_args)
	var max_length: int = _parse_max_length(p_args)
	
	var cache_key: String = "%s|%s|%s|%d" % [url, extract_depth, query.to_lower(), chunks_per_source]
	var cached: String = _read_cache(cache_key)
	if not cached.is_empty():
		return GAC_ToolResult.ok(_truncate(cached, max_length))
	
	var result: GAC_ToolResult = await _request_extract(url, api_key, extract_depth, query, chunks_per_source)
	if result.is_ok():
		var full_text: String = result.get_data()
		_write_cache(cache_key, full_text)
		return GAC_ToolResult.ok(_truncate(full_text, max_length))
	
	return result


# --- Private Functions: Request ---

# 发起提取请求（失败时按 retryable 有限重试）
func _request_extract(p_url: String, p_api_key: String, p_depth: String, p_query: String, p_chunks_per_source: int) -> GAC_ToolResult:
	var payload: Dictionary = {
		"urls": [p_url],
		"extract_depth": p_depth,
		"format": "markdown"
	}
	if not p_query.is_empty():
		payload["query"] = p_query
		payload["chunks_per_source"] = p_chunks_per_source
	
	var body: String = GAC_ToolBox.stringify_json_safe(payload)
	
	var last_error: String = "Unknown network error."
	for attempt: int in range(MAX_RETRIES + 1):
		var response: Dictionary = await _http_post_json(body, p_api_key)
		if response.get("success", false):
			return _parse_response(str(response.get("body", "")), p_url)
		
		last_error = str(response.get("error", "Unknown network error."))
		if not response.get("retryable", false) or attempt >= MAX_RETRIES:
			break
		
		await _sleep(RETRY_BASE_DELAY * float(attempt + 1))
	
	return GAC_ToolResult.fail("Error: %s" % last_error)


# 单次 HTTPS POST（JSON）
# [return]: {success: true, body: String} 或 {success: false, error: String, retryable: bool}
func _http_post_json(p_body: String, p_api_key: String) -> Dictionary:
	var client := HTTPClient.new()
	
	var err: Error = client.connect_to_host(EXTRACT_HOST, EXTRACT_PORT, TLSOptions.client())
	if err != OK:
		client.close()
		return {"success": false, "error": "Connection init failed (%s)." % error_string(err), "retryable": true}
	
	# 阶段 1：DNS + TCP + TLS
	if not await _poll_while_status_in(client, [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING], CONNECT_TIMEOUT):
		client.close()
		return {"success": false, "error": "Connection timeout.", "retryable": true}
	
	var status: int = client.get_status()
	if status != HTTPClient.STATUS_CONNECTED:
		client.close()
		return {"success": false, "error": "Connection failed (%s)." % _status_name(status), "retryable": true}
	
	# 阶段 2：发送请求并等待响应头
	var headers: PackedStringArray = [
		"Authorization: Bearer " + p_api_key,
		"Content-Type: application/json",
		"Accept: application/json",
	]
	err = client.request(HTTPClient.METHOD_POST, EXTRACT_PATH, headers, p_body)
	if err != OK:
		client.close()
		return {"success": false, "error": "Request failed (%s)." % error_string(err), "retryable": true}
	
	if not await _poll_while_status_in(client, [HTTPClient.STATUS_REQUESTING], HEADER_TIMEOUT):
		client.close()
		return {"success": false, "error": "Request timeout.", "retryable": true}
	
	var code: int = client.get_response_code()
	
	# 阶段 3：读取响应体（错误响应同样要读，用于提取服务端错误详情）
	var read_result: Dictionary = await _read_body(client)
	client.close()
	
	if not read_result.get("success", false):
		return {"success": false, "error": str(read_result.get("error", "Response body read failed.")), "retryable": true}
	
	var response_body: String = str(read_result.get("body", ""))
	
	if code != 200:
		var detail: String = _extract_error_detail(response_body)
		var message: String = "HTTP %d" % code
		if not detail.is_empty():
			message += " - " + detail
		return {"success": false, "error": message, "retryable": code >= 500 or code == 429}
	
	return {"success": true, "body": response_body}


# 轮询直至状态离开 p_wait_states；返回 true 表示正常退出，false 表示超时
func _poll_while_status_in(p_client: HTTPClient, p_wait_states: Array, p_timeout: float) -> bool:
	var deadline: int = Time.get_ticks_msec() + int(p_timeout * 1000.0)
	
	while p_client.get_status() in p_wait_states:
		p_client.poll()
		if not p_client.get_status() in p_wait_states:
			return true
		
		await _wait_frame()
		if Time.get_ticks_msec() >= deadline:
			return false
	
	return true


# 读取响应体：带大小上限与超时，并在连接异常中断时明确报因
func _read_body(p_client: HTTPClient) -> Dictionary:
	var body := PackedByteArray()
	var deadline: int = Time.get_ticks_msec() + int(BODY_TIMEOUT * 1000.0)
	
	while p_client.get_status() == HTTPClient.STATUS_BODY:
		p_client.poll()
		var chunk: PackedByteArray = p_client.read_response_body_chunk()
		if not chunk.is_empty():
			if body.size() + chunk.size() > MAX_RESPONSE_BYTES:
				return {"success": false, "error": "Response body exceeds the %d bytes limit." % MAX_RESPONSE_BYTES}
			body.append_array(chunk)
		
		if p_client.get_status() == HTTPClient.STATUS_BODY:
			await _wait_frame()
			if Time.get_ticks_msec() >= deadline:
				return {"success": false, "error": "Response body read timeout."}
	
	# 连接被中途掐断时状态会变为 CONNECTION_ERROR 等，这里显式报因，
	# 否则截断的 body 会以 "Invalid JSON response" 的形式误导排查
	var status: int = p_client.get_status()
	if status != HTTPClient.STATUS_CONNECTED and status != HTTPClient.STATUS_DISCONNECTED:
		return {"success": false, "error": "Connection lost while receiving the response (%s)." % _status_name(status)}
	
	return {"success": true, "body": body.get_string_from_utf8()}


# --- Private Functions: Parsing ---

# 解析 Tavily Extract 响应：取 results 首条的 raw_content 输出
func _parse_response(p_json_text: String, p_requested_url: String) -> GAC_ToolResult:
	var parsed: Variant = JSON.parse_string(p_json_text)
	if not parsed is Dictionary:
		return GAC_ToolResult.fail("Error: Invalid JSON response from the Tavily Extract API.")
	
	var json: Dictionary = parsed
	if json.has("error"):
		return GAC_ToolResult.fail("Error: %s" % str(json.get("error", "Unknown API error.")))
	
	var results_value: Variant = json.get("results", [])
	if not results_value is Array:
		return GAC_ToolResult.fail("Error: Invalid response format from the Tavily Extract API.")
	
	var results: Array = results_value
	if results.is_empty():
		var failure: String = _extract_failure_error(json)
		if failure.is_empty():
			return GAC_ToolResult.fail("Error: No content could be extracted from the URL.")
		return GAC_ToolResult.fail("Error: %s" % failure)
	
	var first: Variant = results[0]
	if not first is Dictionary:
		return GAC_ToolResult.fail("Error: Invalid result item from the Tavily Extract API.")
	
	var entry: Dictionary = first
	var content: String = str(entry.get("raw_content", "")).strip_edges()
	if content.is_empty():
		return GAC_ToolResult.fail("Error: The Tavily Extract API returned empty content for the URL.")
	
	var head_parts: Array[String] = []
	var returned_url: String = str(entry.get("url", "")).strip_edges()
	if not returned_url.is_empty() and returned_url != p_requested_url:
		head_parts.append("Source URL: %s" % returned_url)
	
	if head_parts.is_empty():
		return GAC_ToolResult.ok(content)
	
	return GAC_ToolResult.ok("\n".join(head_parts) + "\n\n" + content)


# 从 failed_results / detail 中取出失败原因
func _extract_failure_error(p_json: Dictionary) -> String:
	var failed_value: Variant = p_json.get("failed_results", [])
	if failed_value is Array:
		for item: Variant in failed_value:
			if not item is Dictionary:
				continue
			var entry: Dictionary = item
			var error_text: String = str(entry.get("error", "")).strip_edges()
			if not error_text.is_empty():
				return error_text.left(MAX_ERROR_DETAIL_CHARS)
	
	var detail: String = _find_error_message(p_json.get("detail", null))
	if not detail.is_empty():
		return detail.left(MAX_ERROR_DETAIL_CHARS)
	
	return ""


# --- Private Functions: Utilities ---

# 解析 extract_depth 参数：仅接受白名单内的值，非法/缺省回退默认
func _parse_extract_depth(p_args: Dictionary) -> String:
	var value: String = str(p_args.get("extract_depth", "")).strip_edges().to_lower()
	if value in EXTRACT_DEPTHS:
		return value
	
	return DEFAULT_EXTRACT_DEPTH


# 解析 chunks_per_source 参数：缺省/非法值回退默认，并夹取到 [1, 5]
func _parse_chunks_per_source(p_args: Dictionary) -> int:
	var raw_value: Variant = p_args.get("chunks_per_source", null)
	if raw_value == null:
		return DEFAULT_CHUNKS_PER_SOURCE
	
	var value: int = int(str(raw_value))
	if value <= 0:
		return DEFAULT_CHUNKS_PER_SOURCE
	
	return clampi(value, 1, MAX_CHUNKS_PER_SOURCE)


# 解析 max_length 参数：缺省/非法值回退默认
func _parse_max_length(p_args: Dictionary) -> int:
	var raw_value: Variant = p_args.get("max_length", null)
	if raw_value == null:
		return DEFAULT_MAX_LENGTH
	
	var value: int = int(str(raw_value))
	if value <= 0:
		return DEFAULT_MAX_LENGTH
	
	return value


# 从错误响应体中提取可读详情（Tavily 失败时返回 {"detail": ...} / {"error": ...}）
# 注意：detail 自身可能是嵌套字典（如 {"detail": {"error": "..."}}）
# 或数组（422 校验错误），直接 str() 会带出花括号噪声，这里逐层下钻取出真正的消息文本
func _extract_error_detail(p_body: String) -> String:
	var trimmed: String = p_body.strip_edges()
	if trimmed.is_empty():
		return ""
	
	var parsed: Variant = JSON.parse_string(trimmed)
	if not parsed is Dictionary:
		return trimmed.left(MAX_ERROR_DETAIL_CHARS)
	
	var message: String = _find_error_message(parsed)
	if message.is_empty():
		return ""
	
	return message.left(MAX_ERROR_DETAIL_CHARS)


# 在错误对象中逐层下钻，取出真正的消息文本（跳过嵌套结构的花括号噪声）
func _find_error_message(p_value: Variant) -> String:
	if p_value == null:
		return ""
	
	if p_value is String or p_value is StringName:
		return str(p_value).strip_edges()
	
	if p_value is Array or p_value is PackedStringArray:
		var parts: PackedStringArray = PackedStringArray()
		for item: Variant in p_value:
			if parts.size() >= MAX_ERROR_ITEMS:
				break
			var nested: String = _find_error_message(item)
			if not nested.is_empty():
				parts.append(nested)
		return "; ".join(parts)
	
	if p_value is Dictionary:
		var dict: Dictionary = p_value
		for key: String in ERROR_MESSAGE_KEYS:
			if dict.has(key):
				var nested: String = _find_error_message(dict[key])
				if not nested.is_empty():
					return nested
		# 无已知消息键 → 退化为整体序列化，至少保留信息
		return JSON.stringify(dict)
	
	return str(p_value)


# 文本截断
func _truncate(p_text: String, p_max_length: int) -> String:
	if p_text.length() > p_max_length:
		return p_text.left(p_max_length) + "\n\n[...truncated at %d characters]" % p_max_length
	
	return p_text


# 状态枚举 → 可读名称
func _status_name(p_status: int) -> String:
	match p_status:
		HTTPClient.STATUS_DISCONNECTED:
			return "disconnected"
		HTTPClient.STATUS_RESOLVING:
			return "resolving host"
		HTTPClient.STATUS_CANT_RESOLVE:
			return "DNS resolution failed"
		HTTPClient.STATUS_CONNECTING:
			return "connecting"
		HTTPClient.STATUS_CANT_CONNECT:
			return "cannot connect"
		HTTPClient.STATUS_CONNECTED:
			return "connected"
		HTTPClient.STATUS_REQUESTING:
			return "requesting"
		HTTPClient.STATUS_BODY:
			return "reading body"
		HTTPClient.STATUS_CONNECTION_ERROR:
			return "connection error"
		HTTPClient.STATUS_TLS_HANDSHAKE_ERROR:
			return "TLS handshake failed"
	
	return "status %d" % p_status


# 等待一帧（比每次轮询新建 SceneTreeTimer 更轻，且不受轮询间隔常量约束）
func _wait_frame() -> void:
	var tree: SceneTree = Engine.get_main_loop() as SceneTree
	if tree == null:
		return
	
	await tree.process_frame


# 延时等待（用于重试退避）
func _sleep(p_seconds: float) -> void:
	var tree: SceneTree = Engine.get_main_loop() as SceneTree
	if tree == null:
		return
	
	await tree.create_timer(p_seconds).timeout


# --- Private Functions: Cache ---

# 读取未过期的缓存结果；未命中或已过期返回空字符串
func _read_cache(p_key: String) -> String:
	var entry: Dictionary = _extract_cache.get(p_key, {})
	if entry.is_empty():
		return ""
	
	if Time.get_ticks_msec() / 1000.0 - float(entry.get("time", 0.0)) > CACHE_TTL_SEC:
		_extract_cache.erase(p_key)
		return ""
	
	return str(entry.get("data", ""))


# 写入缓存（仅成功结果；过大的内容不入缓存）
func _write_cache(p_key: String, p_data: String) -> void:
	if p_data.is_empty() or p_data.length() > CACHE_ENTRY_MAX_CHARS:
		return
	
	if _extract_cache.size() >= CACHE_MAX_ENTRIES:
		_extract_cache.clear()
	
	_extract_cache[p_key] = {
		"time": Time.get_ticks_msec() / 1000.0,
		"data": p_data,
	}
