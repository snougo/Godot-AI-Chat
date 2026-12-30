extends GAC_EditorTool

# 网页抓取工具（Jina Reader API 版）
#
# 调用 POST https://r.jina.ai/ 把目标网页转换为 Markdown 并返回。
# 支持 JavaScript 渲染页面、PDF 与表格；使用插件设置中的 Jina API Key
# （免费 Key 10M tokens）。
# 用 POST + JSON body 传目标 URL（规避 URL 编码与 '#' 路由丢失问题）；
# 响应是 {code, status, data, meta} 信封，正文在 data.content。


# --- Constants ---

const READER_HOST: String = "r.jina.ai"
const READER_PORT: int = 443
const READER_PATH: String = "/"

# 分阶段超时（秒）
const CONNECT_TIMEOUT: float = 10.0
# 需大于发给服务端的 X-Timeout（SERVER_TIMEOUT_SEC）
const HEADER_TIMEOUT: float = 45.0
const BODY_TIMEOUT: float = 20.0

# 发给服务端的等待超时（秒，Jina 上限 180）
const SERVER_TIMEOUT_SEC: int = 30

const MAX_RETRIES: int = 1
const RETRY_BASE_DELAY: float = 0.4

# 429 限速时按 Retry-After 退避的等待上限（秒）
const MAX_RETRY_AFTER_SEC: float = 10.0

# 响应体大小上限（字节）
const MAX_RESPONSE_BYTES: int = 6 * 1024 * 1024

# 错误详情最大字符数
const MAX_ERROR_DETAIL_CHARS: int = 500

# 错误响应体中优先取用的消息键（按优先级）
const ERROR_MESSAGE_KEYS: Array[String] = ["message", "readableMessage", "error", "detail"]

# 错误消息中最多聚合的数组项数
const MAX_ERROR_ITEMS: int = 3

# 引擎白名单：direct = 纯 HTTP 直取（快）；browser = 浏览器渲染（JS 页面）
# 参数缺省或在白名单外时不发送 X-Engine，交由服务端默认
const ENGINES: Array[String] = ["direct", "browser"]

const DEFAULT_MAX_LENGTH: int = 5000

# 相同请求的结果缓存时长（秒）与条目上限：避免重复消耗 token 额度
const CACHE_TTL_SEC: float = 300.0
const CACHE_MAX_ENTRIES: int = 8
const CACHE_ENTRY_MAX_CHARS: int = 512 * 1024


# --- Private Vars ---

# 抓取结果缓存：{ "url|engine|target_selector|wait_for_selector": {"time": float, "data": String} }
static var _fetch_cache: Dictionary = {}


# --- Built-in Functions ---

func _init() -> void:
	tool_name = "jina_fetch_web_content"
	tool_description = "Web fetch via Jina Reader. Renders JavaScript pages and extracts Markdown (also handles PDF and tables). Use when `fetch_web_content` fails or returns too little content, or when the page needs JavaScript rendering."


# --- Public Functions ---

func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"url": {
				"type": "string",
				"description": "The URL of the web page to fetch."
			},
			"engine": {
				"type": "string",
				"enum": ENGINES,
				"description": "Fetch engine. 'direct' is a plain HTTP fetch and fastest. 'browser' renders client-side JavaScript (slower, more complete). Omit to use the service default."
			},
			"target_selector": {
				"type": "string",
				"description": "Optional CSS selector restricting extraction to the matched region."
			},
			"wait_for_selector": {
				"type": "string",
				"description": "Optional CSS selector to wait for before extracting (use for lazily loaded content)."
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
	var api_key: String = settings.jina_api_key.strip_edges()
	if api_key.is_empty():
		return GAC_ToolResult.fail("Error: Jina API Key is not configured. Please set it in the plugin settings.")
	
	var engine: String = _parse_engine(p_args)
	var target_selector: String = str(p_args.get("target_selector", "")).strip_edges()
	var wait_for_selector: String = str(p_args.get("wait_for_selector", "")).strip_edges()
	var max_length: int = _parse_max_length(p_args)
	
	var cache_key: String = "%s|%s|%s|%s" % [url, engine, target_selector, wait_for_selector]
	var cached: String = _read_cache(cache_key)
	if not cached.is_empty():
		return GAC_ToolResult.ok(_truncate(cached, max_length))
	
	var result: GAC_ToolResult = await _request_read(url, api_key, engine, target_selector, wait_for_selector)
	if result.is_ok():
		var full_text: String = result.get_data()
		_write_cache(cache_key, full_text)
		return GAC_ToolResult.ok(_truncate(full_text, max_length))
	
	return result


# --- Private Functions: Request ---

# 发起抓取请求（失败时按 retryable 有限重试；429 按 Retry-After 退避）
func _request_read(p_url: String, p_api_key: String, p_engine: String, p_target_selector: String, p_wait_for_selector: String) -> GAC_ToolResult:
	var body: String = GAC_ToolBox.stringify_json_safe({"url": p_url})
	
	var last_error: String = "Unknown network error."
	for attempt: int in range(MAX_RETRIES + 1):
		var response: Dictionary = await _http_post_json(body, p_api_key, p_engine, p_target_selector, p_wait_for_selector)
		if response.get("success", false):
			return _parse_response(str(response.get("body", "")))
		
		last_error = str(response.get("error", "Unknown network error."))
		if not response.get("retryable", false) or attempt >= MAX_RETRIES:
			break
		
		var wait_s: float = RETRY_BASE_DELAY * float(attempt + 1)
		var retry_after_s: float = float(response.get("retry_after_s", 0.0))
		if retry_after_s > 0.0:
			wait_s = minf(retry_after_s, MAX_RETRY_AFTER_SEC)
		await _sleep(wait_s)
	
	return GAC_ToolResult.fail("Error: %s" % last_error)


# 单次 HTTPS POST（JSON）
# [return]: {success: true, body: String} 或 {success: false, error: String, retryable: bool, retry_after_s: float}
func _http_post_json(p_body: String, p_api_key: String, p_engine: String, p_target_selector: String, p_wait_for_selector: String) -> Dictionary:
	var client := HTTPClient.new()
	
	var err: Error = client.connect_to_host(READER_HOST, READER_PORT, TLSOptions.client())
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
		"X-Respond-With: markdown",
		"X-Timeout: %d" % SERVER_TIMEOUT_SEC,
	]
	if not p_engine.is_empty():
		headers.append("X-Engine: " + p_engine)
	if not p_target_selector.is_empty():
		headers.append("X-Target-Selector: " + p_target_selector)
	if not p_wait_for_selector.is_empty():
		headers.append("X-Wait-For-Selector: " + p_wait_for_selector)
	
	err = client.request(HTTPClient.METHOD_POST, READER_PATH, headers, p_body)
	if err != OK:
		client.close()
		return {"success": false, "error": "Request failed (%s)." % error_string(err), "retryable": true}
	
	if not await _poll_while_status_in(client, [HTTPClient.STATUS_REQUESTING], HEADER_TIMEOUT):
		client.close()
		return {"success": false, "error": "Request timeout.", "retryable": true}
	
	var code: int = client.get_response_code()
	var retry_after_s: float = _parse_retry_after(client.get_response_headers())
	
	# 阶段 3：读取响应体（错误响应同样要读，用于提取服务端错误详情）
	var read_result: Dictionary = await _read_body(client)
	client.close()
	
	if not read_result.get("success", false):
		return {"success": false, "error": str(read_result.get("error", "Response body read failed.")), "retryable": true}
	
	var response_body: String = str(read_result.get("body", ""))
	
	if code != 200:
		var detail: String = _extract_error_detail(response_body)
		var message: String = "HTTP %d" % code
		match code:
			401:
				message += " - Jina API Key is invalid or not authorized."
			402:
				message += " - Jina token balance or free quota may be exhausted."
			422:
				if _extract_error_subcode(response_body) == 42206:
					message += " - No content could be extracted. Try engine='browser' or wait_for_selector, or fall back to fetch_web_content."
				else:
					message += " - Failed to load the target URL."
			429:
				message += " - Rate limit exceeded (free key: 500 RPM)."
			451:
				message += " - Content blocked by Jina for compliance reasons."
		if not detail.is_empty():
			message += " " + detail
		return {"success": false, "error": message, "retryable": code >= 500 or code == 429, "retry_after_s": retry_after_s}
	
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
	
	var status: int = p_client.get_status()
	if status != HTTPClient.STATUS_CONNECTED and status != HTTPClient.STATUS_DISCONNECTED:
		return {"success": false, "error": "Connection lost while receiving the response (%s)." % _status_name(status)}
	
	return {"success": true, "body": body.get_string_from_utf8()}


# --- Private Functions: Parsing ---

# 解析 Jina Reader 响应信封 {code, status, data, meta}，输出标题/URL/用量 + Markdown 正文
func _parse_response(p_json_text: String) -> GAC_ToolResult:
	var parsed: Variant = JSON.parse_string(p_json_text)
	if not parsed is Dictionary:
		return GAC_ToolResult.fail("Error: Invalid JSON response from the Jina Reader API.")
	
	var json: Dictionary = parsed
	var data_value: Variant = json.get("data", null)
	if not data_value is Dictionary:
		var err_detail: String = _extract_error_detail(p_json_text)
		if err_detail.is_empty():
			err_detail = "The Jina Reader API returned no data."
		return GAC_ToolResult.fail("Error: %s" % err_detail)
	
	var data: Dictionary = data_value
	var content: String = str(data.get("content", "")).strip_edges()
	var warning: String = str(data.get("warning", "")).strip_edges()
	
	# 目标站返回的错误（如 404）仍以 HTTP 200 落地，只在 warning 里体现，
	# 此时 content 往往是占位文本 "Unknown."，必须判为失败而不是当作正文
	if warning.to_lower().contains("returned error"):
		return GAC_ToolResult.fail("Error: %s" % warning)
	
	if content.is_empty():
		if not warning.is_empty():
			return GAC_ToolResult.fail("Error: %s" % warning)
		return GAC_ToolResult.fail("Error: The Jina Reader API returned empty content for the URL.")
	
	var head_parts: Array[String] = []
	if not warning.is_empty():
		head_parts.append("[WARNING from Jina Reader] %s" % warning)
	
	var title: String = str(data.get("title", "")).strip_edges()
	if not title.is_empty():
		head_parts.append("Title: %s" % title)
	
	var returned_url: String = str(data.get("url", "")).strip_edges()
	if not returned_url.is_empty():
		head_parts.append("Source URL: %s" % returned_url)
	
	var tokens: int = _extract_token_usage(data)
	if tokens > 0:
		head_parts.append("Tokens used: %d" % tokens)
	
	if head_parts.is_empty():
		return GAC_ToolResult.ok(content)
	
	return GAC_ToolResult.ok("\n".join(head_parts) + "\n\n" + content)


# 取 data.usage.tokens
func _extract_token_usage(p_data: Dictionary) -> int:
	var usage_value: Variant = p_data.get("usage", null)
	if not usage_value is Dictionary:
		return 0
	
	var usage: Dictionary = usage_value
	return int(usage.get("tokens", 0))


# --- Private Functions: Utilities ---

# 解析 engine 参数：仅接受白名单内的值；缺省/非法返回空串（不发送 X-Engine）
func _parse_engine(p_args: Dictionary) -> String:
	var value: String = str(p_args.get("engine", "")).strip_edges().to_lower()
	if value in ENGINES:
		return value
	
	return ""


# 解析 max_length 参数：缺省/非法值回退默认
func _parse_max_length(p_args: Dictionary) -> int:
	var raw_value: Variant = p_args.get("max_length", null)
	if raw_value == null:
		return DEFAULT_MAX_LENGTH
	
	var value: int = int(str(raw_value))
	if value <= 0:
		return DEFAULT_MAX_LENGTH
	
	return value


# 从 Retry-After 响应头解析等待秒数（仅支持整数秒形式）
func _parse_retry_after(p_headers: PackedStringArray) -> float:
	for raw_header: String in p_headers:
		var colon: int = raw_header.find(":")
		if colon < 0:
			continue
		var header_name: String = raw_header.substr(0, colon).strip_edges().to_lower()
		if header_name != "retry-after":
			continue
		var value: String = raw_header.substr(colon + 1).strip_edges()
		if value.is_valid_int():
			return float(int(value))
	return 0.0


# 从错误响应体中提取可读详情（Jina 失败时返回 {code, status, name, message, ...}）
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
	
	# 附上扩展状态子码（如 42903 限速 / 42206 无内容），便于区分失败原因
	var json: Dictionary = parsed
	if json.has("status") and int(json.get("status", 0)) != 0:
		message = "(status %d) %s" % [int(json.get("status", 0)), message]
	
	return message.left(MAX_ERROR_DETAIL_CHARS)


# 取错误响应信封里的扩展状态子码（如 42206 无内容 / 42203 域名解析失败）；解析失败返回 0
func _extract_error_subcode(p_body: String) -> int:
	var parsed: Variant = JSON.parse_string(p_body)
	if not parsed is Dictionary:
		return 0
	return int((parsed as Dictionary).get("status", 0))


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
	var entry: Dictionary = _fetch_cache.get(p_key, {})
	if entry.is_empty():
		return ""
	
	if Time.get_ticks_msec() / 1000.0 - float(entry.get("time", 0.0)) > CACHE_TTL_SEC:
		_fetch_cache.erase(p_key)
		return ""
	
	return str(entry.get("data", ""))


# 写入缓存（仅成功结果；过大的内容不入缓存）
func _write_cache(p_key: String, p_data: String) -> void:
	if p_data.is_empty() or p_data.length() > CACHE_ENTRY_MAX_CHARS:
		return
	
	if _fetch_cache.size() >= CACHE_MAX_ENTRIES:
		_fetch_cache.clear()
	
	_fetch_cache[p_key] = {
		"time": Time.get_ticks_msec() / 1000.0,
		"data": p_data,
	}
