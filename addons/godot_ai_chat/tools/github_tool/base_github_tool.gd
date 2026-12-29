class_name GAC_BaseGithubTool
extends GAC_EditorTool

## GitHub 工具公共基类
##
## 提供 GitHub 相关工具共享的能力：HTTPS 网络请求、repo/version/path 输入校验与规范化、文本截断。
## 子类只需聚焦各自的业务逻辑（目录列表 / 文件抓取 / 分支列表 / PR 阅读）。
##
## 网络层针对 GitHub 的实际行为做了处理：
## - 未认证请求配额按 IP 共用（core 60 次/小时），因此用进程内缓存避免重复抓取
## - raw.githubusercontent.com 的 503/429 与 api.github.com 的限流同为瞬时失败，做有限重试
## - 非 200 响应按状态码分类描述（404 ≠ 限流 ≠ 服务端暂时不可用）


# --- Constants ---

# 分阶段超时（秒）：连接 / 等待响应头 / 读取响应体。按真实时间计，不按迭代次数
const CONNECT_TIMEOUT: float = 10.0
const HEADER_TIMEOUT: float = 15.0
const BODY_TIMEOUT: float = 25.0
const POLL_DELAY: float = 0.01

# 瞬时失败的重试：只对 5xx / 连接错误做退避重试；
# 限流（403/429）只在服务端给出的等待足够短时才重试
# （GitHub 警告：在限流期内持续请求可能导致集成被封禁）
const MAX_RETRIES: int = 2
const RETRY_BASE_DELAY: float = 0.5
const RETRY_MAX_WAIT: float = 5.0
const MAX_REDIRECTS: int = 3

# 成功响应的缓存时长（秒）与条目上限
const CACHE_TTL_SEC: float = 600.0
const CACHE_MAX_ENTRIES: int = 100
const CACHE_ENTRY_MAX_BYTES: int = 512 * 1024

const RAW_HOST: String = "raw.githubusercontent.com"
const API_HOST: String = "api.github.com"

# GitHub 硬性要求 User-Agent；Accept 与 API 版本显式固定，避免默认版本变更导致行为漂移
const USER_AGENT: String = "GodotAIChat/1.0"
const ACCEPT_MEDIA_TYPE: String = "application/vnd.github+json"
const API_VERSION: String = "2022-11-28"

# 输入白名单：防止 URL 注入
const _ALLOWED_REPO_CHARS: String = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
const _ALLOWED_PATH_CHARS: String = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-"
const _ALLOWED_VERSION_CHARS: String = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"

const URLHelper := preload("res://addons/godot_ai_chat/src/helper/url_helper.gd")


# --- Private Vars ---

# 成功响应缓存：key = host + path，value = {"time": 写入时的秒数, "response": 响应字典}
static var _http_cache: Dictionary = {}


# --- Public Functions ---

## 规范化 repo 参数：空值回退到默认仓库
## [param p_repo]: 用户传入的仓库名
## [param p_default]: 默认仓库名
func normalize_repo(p_repo: String, p_default: String) -> String:
	var repo := p_repo.strip_edges()
	if repo.is_empty():
		repo = p_default
	
	return repo


## 校验 repo 格式（owner/repo）
## 两段均非空、长度 ≤ 100，且仅含 [A-Za-z0-9._-]
func is_valid_repo(p_repo: String) -> bool:
	if p_repo.count("/") != 1:
		return false
	
	var parts: PackedStringArray = p_repo.split("/")
	if parts.size() != 2:
		return false
	
	for part in parts:
		if part.is_empty() or part.length() > 100:
			return false
		for ch in part:
			if _ALLOWED_REPO_CHARS.find(ch) == -1:
				return false
	
	return true


## 校验版本号（tag / 分支 / commit hash）
func is_valid_version(p_version: String) -> bool:
	for ch in p_version:
		if _ALLOWED_VERSION_CHARS.find(ch) == -1:
			return false
	
	return true


## 规范化并校验 version 参数：空值或含非法字符时返回空字符串
## [param p_value]: 用户传入的版本值（git tag / 分支 / commit hash）
## [return]: 合法的版本字符串；空或非法时返回 ""
func normalize_version(p_value: String) -> String:
	var version := p_value.strip_edges()
	if version.is_empty() or not is_valid_version(version):
		return ""
	
	return version


## 校验仓库内路径（文件或目录）
func is_valid_path(p_path: String) -> bool:
	for ch in p_path:
		if _ALLOWED_PATH_CHARS.find(ch) == -1:
			return false
	
	return true


## 规范化仓库内路径：统一反斜杠、剥离前导 './'、过滤空段（自动消除首尾/重复斜杠）
## 如 'core/' -> 'core'、'/core/' -> 'core'、'./core' -> 'core'、'a//b' -> 'a/b'
## [param p_path]: 用户传入的路径
func normalize_path(p_path: String) -> String:
	var path := p_path.replace("\\", "/").strip_edges()
	while path.begins_with("./"):
		path = path.substr(2)
	
	var segments: PackedStringArray = path.split("/", false)
	return "/".join(segments)


## 文本截断：超长时保留头部并追加截断标记
func truncate_text(p_text: String, p_max_length: int) -> String:
	if p_text.length() > p_max_length:
		return p_text.left(p_max_length) + "\n\n[...truncated at %d characters]" % p_max_length
	
	return p_text


## 安全读取字典中可能为 null 的字段，归一化为 Dictionary。
## GitHub API 用 null 表示「无值」（例如 issue 的 milestone、已注销账号的 user），
## 而 Dictionary.get() 仅当键缺失时才返回默认值；键存在但值为 null 时返回 Nil，
## 赋给 Dictionary 类型变量会触发 "assign value of type 'Nil'" 运行时错误。
## [param p_json]: 源字典
## [param p_key]: 字段名
## [return]: 值为 Dictionary 时原样返回，否则返回空 Dictionary
func get_dict_field(p_json: Dictionary, p_key: String) -> Dictionary:
	var value: Variant = p_json.get(p_key)
	return value if value is Dictionary else {}


## 通用 HTTPS GET 请求：进程内缓存 + 瞬时失败重试 + 重定向跟随 + 响应头解析
## [param p_host]: 目标主机（RAW_HOST 或 API_HOST）
## [param p_path]: 请求路径（含 query string）
## [return]: 成功时 {"code": int, "body": PackedByteArray, "headers": Dictionary}（headers 为小写键）；
##           连接/超时类失败时 {"error": String}
func http_get(p_host: String, p_path: String) -> Dictionary:
	var cache_key: String = p_host + p_path
	var cached: Dictionary = _read_cache(cache_key)
	if not cached.is_empty():
		return cached
	
	var response: Dictionary = {}
	for attempt in range(MAX_RETRIES + 1):
		response = await _http_get_follow_redirects(p_host, p_path)
		
		if not response.has("error") and int(response.get("code", 0)) == 200:
			_write_cache(cache_key, response)
			return response
		
		if attempt >= MAX_RETRIES:
			break
		
		var wait_seconds: float = _backoff_delay(attempt) if response.has("error") else _next_retry_wait(response, attempt)
		if wait_seconds < 0.0:
			break
		await _sleep(wait_seconds)
	
	return response


## 把响应转成面向模型的错误文本，明确区分「不存在」「限流」「服务端暂时不可用」
## [param p_response]: http_get 的返回
## [param p_not_found]: 404 时描述被请求对象，如 "File 'core/object/object.cpp' (repo: godotengine/godot, version: 4.9)"
## [return]: 错误文本（始终非空）
func build_http_error(p_response: Dictionary, p_not_found: String) -> String:
	if p_response.has("error"):
		return "Error: " + str(p_response.error)
	
	var code: int = int(p_response.get("code", 0))
	var headers: Dictionary = p_response.get("headers", {})
	var message_suffix: String = _extract_response_message(p_response)
	var limit_suffix: String = describe_rate_limit(headers)
	
	if code == 404:
		return "Error: HTTP 404 - %s not found.%s" % [p_not_found, message_suffix]
	
	if code == 403 or code == 429:
		return "Error: HTTP %d - GitHub refused the request (rate limit or access restriction, NOT a wrong path). Unauthenticated quotas are shared per IP (core: 60 requests/hour, search: 10 requests/minute); wait before retrying.%s%s" % [
			code, message_suffix, limit_suffix
		]
	
	if code == 502 or code == 503 or code == 504:
		return "Error: HTTP %d - GitHub is temporarily unavailable on the server side (NOT a wrong path). This is transient; try again later.%s%s" % [
			code, message_suffix, limit_suffix
		]
	
	return "Error: HTTP %d.%s%s" % [code, message_suffix, limit_suffix]


## 把限流相关响应头转成一句可操作提示（条件触发：没有这些头时返回空字符串）
## [param p_headers]: http_get 返回的小写键响应头字典
## [return]: 形如 " Rate limit info: core quota: 0/60 remaining; resets at ... UTC." 的文本；无信息时返回 ""
func describe_rate_limit(p_headers: Dictionary) -> String:
	var parts: Array[String] = []
	
	var remaining: String = str(p_headers.get("x-ratelimit-remaining", ""))
	if not remaining.is_empty():
		var limit: String = str(p_headers.get("x-ratelimit-limit", ""))
		var resource: String = str(p_headers.get("x-ratelimit-resource", "core"))
		var quota: String = "%s/%s remaining" % [remaining, limit] if not limit.is_empty() else "%s remaining" % remaining
		parts.append("%s quota: %s" % [resource, quota])
	
	var reset_unix: int = int(str(p_headers.get("x-ratelimit-reset", "0")))
	if reset_unix > 0:
		parts.append("resets at %s UTC" % Time.get_datetime_string_from_unix_time(reset_unix, true))
	
	var retry_after: String = str(p_headers.get("retry-after", "")).strip_edges()
	if not retry_after.is_empty():
		parts.append("server asks to wait %s s" % retry_after)
	
	if parts.is_empty():
		return ""
	
	return " Rate limit info: " + "; ".join(PackedStringArray(parts)) + "."


# --- Private Functions ---

# 发起一次请求并跟随重定向（仓库改名 / 转移时 raw 与 api 都会返回 301）
# [return]: _http_get_single 的返回值；重定向次数超限返回 {"error": ...}
func _http_get_follow_redirects(p_host: String, p_path: String) -> Dictionary:
	var host: String = p_host
	var path: String = p_path
	
	for _hop in range(MAX_REDIRECTS + 1):
		var response: Dictionary = await _http_get_single(host, path)
		if response.has("error"):
			return response
		
		var code: int = int(response.get("code", 0))
		if code < 300 or code >= 400:
			return response
		
		var headers: Dictionary = response.get("headers", {})
		var location: String = str(headers.get("location", "")).strip_edges()
		if location.is_empty():
			return response
		
		if location.begins_with("http://") or location.begins_with("https://"):
			var parts: Dictionary = URLHelper.parse_url(location)
			host = str(parts.get("host", host))
			path = str(parts.get("path", path))
		else:
			path = location if location.begins_with("/") else "/" + location
	
	return {"error": "Too many redirects (>%d) for %s%s" % [MAX_REDIRECTS, p_host, p_path]}


# 单次 HTTPS GET（不跟随重定向）：分阶段真实耗时超时 + 响应完整性校验
# [return]: {"code": int, "body": PackedByteArray, "headers": Dictionary} 或 {"error": String}
func _http_get_single(p_host: String, p_path: String) -> Dictionary:
	var client := HTTPClient.new()
	
	var err: Error = client.connect_to_host(p_host, 443, TLSOptions.client())
	if err != OK:
		client.close()
		return {"error": "Connection init failed (%s) for %s" % [error_string(err), p_host]}
	
	if not await _poll_until_not(client, [HTTPClient.STATUS_CONNECTING, HTTPClient.STATUS_RESOLVING], CONNECT_TIMEOUT):
		client.close()
		return {"error": "Connection timeout (%d s) for %s" % [int(CONNECT_TIMEOUT), p_host]}
	
	if client.get_status() != HTTPClient.STATUS_CONNECTED:
		var connect_status: String = _status_to_text(client.get_status())
		client.close()
		return {"error": "Connection failed (%s) for %s" % [connect_status, p_host]}
	
	err = client.request(HTTPClient.METHOD_GET, p_path, _build_request_headers())
	if err != OK:
		client.close()
		return {"error": "Request failed (%s) for %s" % [error_string(err), p_path]}
	
	if not await _poll_until_not(client, [HTTPClient.STATUS_REQUESTING], HEADER_TIMEOUT):
		client.close()
		return {"error": "No response headers within %d s for %s" % [int(HEADER_TIMEOUT), p_path]}
	
	if not client.has_response():
		var request_status: String = _status_to_text(client.get_status())
		client.close()
		return {"error": "Connection interrupted before a response arrived (%s)" % request_status}
	
	var code: int = client.get_response_code()
	var headers: Dictionary = _collect_response_headers(client)
	
	# 读响应体：带真实耗时上限。
	# poll() 可能把状态改成 CONNECTION_ERROR / DISCONNECTED，此时再调 read_response_body_chunk()
	# 会触发引擎报错，所以必须先判断状态再读
	var body := PackedByteArray()
	var deadline_ms: int = Time.get_ticks_msec() + int(BODY_TIMEOUT * 1000.0)
	while client.get_status() == HTTPClient.STATUS_BODY:
		client.poll()
		if client.get_status() == HTTPClient.STATUS_BODY:
			var chunk: PackedByteArray = client.read_response_body_chunk()
			if not chunk.is_empty():
				body.append_array(chunk)
		if client.get_status() != HTTPClient.STATUS_BODY:
			break
		if Time.get_ticks_msec() >= deadline_ms:
			client.close()
			return {"error": "Response body download timed out after %d s (received %d bytes)" % [int(BODY_TIMEOUT), body.size()]}
		await _sleep(POLL_DELAY)
	
	var end_status: HTTPClient.Status = client.get_status()
	client.close()
	
	# 半途断连必须报错：静默返回半截内容会被当成完整文件交给模型
	if end_status in [
		HTTPClient.STATUS_CONNECTION_ERROR,
		HTTPClient.STATUS_CANT_CONNECT,
		HTTPClient.STATUS_CANT_RESOLVE,
		HTTPClient.STATUS_TLS_HANDSHAKE_ERROR
	]:
		return {"error": "Connection interrupted while reading the response body (%s, received %d bytes)" % [_status_to_text(end_status), body.size()]}
	
	var declared_length: int = int(str(headers.get("content-length", "-1")))
	if declared_length >= 0 and body.size() != declared_length:
		return {"error": "Incomplete response body: received %d of %d bytes" % [body.size(), declared_length]}
	
	return {"code": code, "body": body, "headers": headers}


# 请求头：User-Agent 为 GitHub 硬性要求；Accept 与 API 版本按官方文档显式固定
func _build_request_headers() -> PackedStringArray:
	return PackedStringArray([
		"User-Agent: " + USER_AGENT,
		"Accept: " + ACCEPT_MEDIA_TYPE,
		"X-GitHub-Api-Version: " + API_VERSION,
	])


# 收集响应头为小写键字典（同名头只保留第一个）
func _collect_response_headers(p_client: HTTPClient) -> Dictionary:
	var headers: Dictionary = {}
	for raw_header: String in p_client.get_response_headers():
		var separator: int = raw_header.find(":")
		if separator <= 0:
			continue
		var key: String = raw_header.substr(0, separator).strip_edges().to_lower()
		if not headers.has(key):
			headers[key] = raw_header.substr(separator + 1).strip_edges()
	
	return headers


# 轮询直至 HTTPClient 状态离开 p_wait_states；返回 false 表示超时
# 按真实时间计时（Time.get_ticks_msec）：每次 await 至少跨一帧，用迭代次数累加会严重低估超时
func _poll_until_not(p_client: HTTPClient, p_wait_states: Array, p_timeout: float) -> bool:
	var deadline_ms: int = Time.get_ticks_msec() + int(p_timeout * 1000.0)
	while p_client.get_status() in p_wait_states:
		p_client.poll()
		if not (p_client.get_status() in p_wait_states):
			return true
		if Time.get_ticks_msec() >= deadline_ms:
			return false
		await _sleep(POLL_DELAY)
	
	return true


# 等待（用主循环计时器保持 await，让编辑器主循环继续运转）
func _sleep(p_seconds: float) -> void:
	var tree: SceneTree = Engine.get_main_loop() as SceneTree
	if tree == null:
		return
	await tree.create_timer(p_seconds).timeout


# 指数退避 + 抖动（抖动避免并发请求在同一时刻一起重试）
func _backoff_delay(p_attempt: int) -> float:
	var delay: float = RETRY_BASE_DELAY * pow(2.0, float(p_attempt))
	return clampf(delay * randf_range(0.8, 1.2), 0.0, RETRY_MAX_WAIT)


# 计算下一次重试的等待秒数；返回 -1 表示不应重试（直接返回响应，由错误文本提示稍后再试）
func _next_retry_wait(p_response: Dictionary, p_attempt: int) -> float:
	var code: int = int(p_response.get("code", 0))
	var headers: Dictionary = p_response.get("headers", {})
	var retry_after: float = _parse_retry_after(str(headers.get("retry-after", "")))
	
	# 限流（403/429）：只有服务端给出的等待足够短时才重试
	if code == 403 or code == 429:
		if retry_after >= 0.0 and retry_after <= RETRY_MAX_WAIT:
			return retry_after
		return -1.0
	
	# 服务端瞬时错误（502/503/504）：优先服从 Retry-After，否则指数退避
	if code == 502 or code == 503 or code == 504:
		if retry_after >= 0.0:
			return retry_after if retry_after <= RETRY_MAX_WAIT else -1.0
		return _backoff_delay(p_attempt)
	
	return -1.0


# 解析 Retry-After 头（GitHub 的语义是秒数）；缺失或不可解析返回 -1
func _parse_retry_after(p_value: String) -> float:
	var value: String = p_value.strip_edges()
	if value.is_empty() or not value.is_valid_float():
		return -1.0
	return maxf(value.to_float(), 0.0)


# 从响应体提取 GitHub 的错误 message（API 返回 JSON；raw 返回纯文本）
# [return]: 可直接拼接的文本（带前导空格）；无有效信息时返回 ""
func _extract_response_message(p_response: Dictionary) -> String:
	var body: PackedByteArray = p_response.get("body", PackedByteArray())
	if body.is_empty():
		return ""
	
	var text: String = body.get_string_from_utf8().strip_edges()
	if text.is_empty():
		return ""
	
	if text.begins_with("{"):
		var json: Variant = JSON.parse_string(text)
		if json is Dictionary:
			var data: Dictionary = json
			var message: String = str(data.get("message", "")).strip_edges()
			if not message.is_empty():
				return " API message: %s" % message
		return ""
	
	# 纯文本：raw 的 "404: Not Found" 与状态码重复，丢弃；其余短文本附上
	if text.length() <= 200 and not text.begins_with("404"):
		return " Response: %s" % text
	
	return ""


# HTTPClient 状态转文本（用于错误文案）
func _status_to_text(p_status: int) -> String:
	match p_status:
		HTTPClient.STATUS_DISCONNECTED:
			return "DISCONNECTED"
		HTTPClient.STATUS_RESOLVING:
			return "RESOLVING"
		HTTPClient.STATUS_CANT_RESOLVE:
			return "CANT_RESOLVE"
		HTTPClient.STATUS_CONNECTING:
			return "CONNECTING"
		HTTPClient.STATUS_CANT_CONNECT:
			return "CANT_CONNECT"
		HTTPClient.STATUS_CONNECTED:
			return "CONNECTED"
		HTTPClient.STATUS_REQUESTING:
			return "REQUESTING"
		HTTPClient.STATUS_BODY:
			return "BODY"
		HTTPClient.STATUS_CONNECTION_ERROR:
			return "CONNECTION_ERROR"
		HTTPClient.STATUS_TLS_HANDSHAKE_ERROR:
			return "TLS_HANDSHAKE_ERROR"
	
	return "UNKNOWN(%d)" % p_status


# --- Private Functions: Cache ---

# 读取未过期的缓存响应；未命中或已过期返回空字典
func _read_cache(p_key: String) -> Dictionary:
	var entry: Dictionary = _http_cache.get(p_key, {})
	if entry.is_empty():
		return {}
	
	if Time.get_ticks_msec() / 1000.0 - float(entry.get("time", 0.0)) > CACHE_TTL_SEC:
		_http_cache.erase(p_key)
		return {}
	
	return entry.get("response", {})


# 写入缓存（仅成功响应；过大的响应不缓存）
func _write_cache(p_key: String, p_response: Dictionary) -> void:
	var body: PackedByteArray = p_response.get("body", PackedByteArray())
	if body.size() > CACHE_ENTRY_MAX_BYTES:
		return
	
	if _http_cache.size() >= CACHE_MAX_ENTRIES:
		_http_cache.clear()
	
	_http_cache[p_key] = {
		"time": Time.get_ticks_msec() / 1000.0,
		"response": p_response,
	}
