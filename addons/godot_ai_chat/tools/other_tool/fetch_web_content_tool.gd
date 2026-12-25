extends GAC_EditorTool

# 网页内容抓取与提取工具
#
# 使用 HTTPClient（无需场景树）+ 内建 HTML 解析器实现，不依赖任何第三方插件。
# 支持 CSS 选择器定位内容、自动正文检测、字符集嗅探、Content-Encoding 解压、
# 分阶段超时与短期缓存。


# --- Constants ---

const CONNECT_TIMEOUT: float = 10.0
const HEADER_TIMEOUT: float = 15.0
const BODY_TIMEOUT: float = 25.0
const POLL_DELAY: float = 0.01
const MAX_REDIRECTS: int = 5
const MAX_RETRIES: int = 1

# 响应体大小上限（字节），同时用于解压后的输出上限保护
const MAX_BODY_BYTES: int = 6 * 1024 * 1024

# 字符集嗅探时 <meta charset> 的扫描范围（字节）：长 <head> 的 meta 可能超过 2KB
const META_SNIFF_BYTES: int = 8192

# 同一 URL 的抓取结果缓存时长（秒）与条目数上限
const CACHE_TTL_SEC: float = 300.0
const CACHE_MAX_ENTRIES: int = 4
const CACHE_ENTRY_MAX_CHARS: int = 512 * 1024

# 正文少于该字符数即视为抓取失败（反爬 / 需登录 / JS 渲染）
# 若真实短内容被误判为失败，调小此值即可
const MIN_CONTENT_CHARS: int = 200

# 正文短于该值且页面标记很大时，提示可能是 JS 渲染页面
const SPARSE_CONTENT_CHARS: int = 1000
const SPARSE_PAGE_BYTES: int = 200000

# 失败信息中携带的正文预览长度
const PREVIEW_CHARS: int = 300

# 反爬 / 风控页面的特征标记（仅用于失败路径，不会误伤正常抓取）
# 匹配对象是"标题 + 正文前 4KB"，全部小写
const ANTIBOT_MARKERS: Array[String] = [
	"验证码", "请输入验证码", "安全验证", "人机验证", "滑动验证",
	"访问过于频繁", "访问受限", "just a moment", "attention required",
	"checking your browser", "enable javascript and cookies to continue",
	"cf-browser-verification", "verify you are human", "ddos protection",
	"robot check", "access denied", "captcha"
]

# 自动正文检测：候选标签 / 候选 id·class 关键词
const CANDIDATE_TAGS: Array[String] = ["article", "main", "body"]
const CANDIDATE_KEYWORDS: Array[String] = [
	"post-content", "article-content", "entry-content", "post-body",
	"markdown-body", "doc-content", "content", "main", "article", "post"
]

# 块级标签：提取文本时在其前后换行
# 未列出的标签按行内元素处理，与行内文本拼在同一行
const BLOCK_TAGS: Array[String] = [
	"address", "article", "aside", "blockquote", "body", "caption", "center",
	"dd", "details", "dialog", "dir", "div", "dl", "dt", "fieldset",
	"figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4",
	"h5", "h6", "header", "hgroup", "hr", "html", "li", "main", "menu",
	"nav", "ol", "p", "pre", "section", "summary", "table", "tbody",
	"td", "tfoot", "th", "thead", "tr", "ul",
]

# 正文候选打分权重
const PARAGRAPH_BONUS: float = 40.0
const MIN_CANDIDATE_CHARS: int = 120
const MAX_LINK_DENSITY: float = 0.9
const MAX_PARAGRAPHS_SCORED: int = 20

# 链接块过滤：块内链接文本占比 ≥ 该值、链接数 ≥ _MIN_BLOCK_LINK_COUNT、
# 文本 ≥ MIN_BLOCK_CHARS 时，整块从 DOM 摘除（导航 / 相关推荐 / 页脚）
const MIN_BLOCK_LINK_DENSITY: float = 0.5
const MIN_BLOCK_LINK_COUNT: int = 3
const MIN_BLOCK_CHARS: int = 50

# 正文节点自身链接密度 ≥ 该值时视为"目录页 / 列表页"，禁用过滤以免清空正文
const MAX_CONTENT_LINK_DENSITY: float = 0.6

# 模拟浏览器 UA，避免被 Cloudflare 等 WAF 直接拦截
const BROWSER_UA: String = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

# 解析期直接丢弃的噪音标签（整棵子树不进 DOM）
const NOISE_TAGS: Array[String] = [
	"script", "style", "nav", "footer", "header", "aside",
	"noscript", "iframe", "svg", "template", "form", "button", "select", "canvas"
]

# 需要折叠为普通空格的"类空格"字符集合（正则字符类内容）
# 覆盖：ASCII 空白、不换行空格 U+00A0、Unicode 空格 U+2000–U+200B、U+202F、U+205F、
# 全角空格 U+3000、零宽 BOM U+FEFF
# 注意：不要用 \v 表示垂直制表符——PCRE2 中 \v 会匹配换行符 \n，会把正文所有换行吞掉
const BLANK_CHARS: String = " \\t\\f\\x{000B}\\x{00A0}\\x{2000}-\\x{200B}\\x{202F}\\x{205F}\\x{3000}\\x{FEFF}"


# --- Private Vars ---

# 抓取结果缓存：{ url: {"time": float, "response": Dictionary} }
static var _fetch_cache: Dictionary = {}


# --- Built-in Functions ---

func _init() -> void:
	tool_name = "fetch_web_content"
	tool_description = "Local web fetch tool (local HTTP, no credits, no JavaScript). Returns plain text. Use when `tavily_fetch_web_content` fails or unavailable; supports CSS content_selector."


# --- Public Functions ---

func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"url": {
				"type": "string",
				"description": "The URL of the web page to fetch."
			},
			"content_selector": {
				"type": "string",
				"description": "Optional CSS selector to pinpoint the content area. " + \
					"Examples: 'article', '#main-content', '.post-body', 'div.content p'. " + \
					"If empty, the tool will auto-detect the main content."
			},
			"max_length": {
				"type": "integer",
				"description": "Maximum character length of the returned text. Default: 5000.",
				"default": 5000
			},
			"include_links": {
				"type": "boolean",
				"description": "If true, keeps hyperlink text visible in output. Default: false.",
				"default": false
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
	
	var selector: String = str(p_args.get("content_selector", "")).strip_edges()
	
	var max_length: int = int(p_args.get("max_length", 5000))
	if max_length <= 0:
		max_length = 5000
	
	var include_links: bool = bool(p_args.get("include_links", false))
	
	# 1. 获取内容（自动跟随重定向）
	var fetched: Dictionary = await _fetch_with_redirects(url)
	if not fetched.get("success", false):
		return GAC_ToolResult.fail("Error: %s" % str(fetched.get("error", "Failed to fetch content from URL.")))
	
	var body: String = str(fetched.get("body", ""))
	var content_type: String = str(fetched.get("content_type", ""))
	var final_url: String = str(fetched.get("url", url))
	var status_code: int = int(fetched.get("code", 0))
	
	if body.strip_edges().is_empty():
		return GAC_ToolResult.fail(_build_short_content_error(final_url, status_code, content_type, "", body, ""))
	
	# 2. 非 HTML 响应处理
	var kind: String = _classify_content_type(content_type)
	if kind == "pdf":
		return GAC_ToolResult.fail("Error: The URL points to a PDF document, which this tool cannot extract. Try a documentation page that hosts the content as HTML.")
	if kind == "image":
		return GAC_ToolResult.fail("Error: The URL points to an image, which this tool cannot extract.")
	
	var stripped: String = body.strip_edges()
	if kind == "text" or stripped.begins_with("{") or stripped.begins_with("["):
		return GAC_ToolResult.ok(_truncate(body, max_length))
	
	# 3. 解析 HTML（噪音标签解析期丢弃）
	var document: GAC_AIChatHtmlDocument = GAC_AIChatHtmlParser.parse(body, PackedStringArray(NOISE_TAGS))
	var content_node: GAC_AIChatHtmlNode = _locate_content(document, selector)
	if content_node == null and not selector.is_empty():
		# 选择器可能命中了被丢弃的噪音标签，退化重解析一次
		document = GAC_AIChatHtmlParser.parse(body)
		content_node = _locate_content(document, selector)
	if content_node == null:
		return GAC_ToolResult.fail("Error: Could not locate content on the page.")
	
	# 4. 剔除"链接块"（导航 / 相关推荐 / 页脚等几乎全是链接的容器）
	_prune_link_blocks(content_node)
	
	# 5. 提取文本
	var title: String = document.get_title()
	var base_url: String = _find_base_url(document, final_url)
	var raw_text: String = _shrink_whitespace(_extract_text(content_node, include_links, base_url))
	
	# 6. 正文过短 → 判定为抓取失败，并给出可诊断的原因（反爬 / 需登录 / JS 渲染）
	if raw_text.length() < MIN_CONTENT_CHARS:
		return GAC_ToolResult.fail(_build_short_content_error(final_url, status_code, content_type, title, body, raw_text))
	
	# 稀疏提示必须用截断前的长度判断：否则 max_length < SPARSE_CONTENT_CHARS 时会必然误报
	var extracted_length: int = raw_text.length()
	raw_text = _truncate(raw_text, max_length)
	
	# 7. 组装输出
	var head_parts: Array[String] = []
	if not title.is_empty():
		head_parts.append("Page Title: %s" % title)
	if final_url != url:
		head_parts.append("Source URL: %s" % final_url)
	if extracted_length < SPARSE_CONTENT_CHARS and body.length() > SPARSE_PAGE_BYTES:
		head_parts.append("Note: the extracted text is very short while the page markup is large; this page likely renders its content with JavaScript, which this tool cannot execute.")
	
	if head_parts.is_empty():
		return GAC_ToolResult.ok(raw_text)
	
	return GAC_ToolResult.ok("\n".join(head_parts) + "\n\n" + raw_text)


# --- Private Functions: Network ---

# 发起 GET 请求并自动跟随重定向
# [return]: {success: bool, error?: String, body?: String, content_type?: String, url?: String}
func _fetch_with_redirects(p_url: String) -> Dictionary:
	var current_url: String = p_url
	var visited: Array[String] = []
	
	for _hop in range(MAX_REDIRECTS + 1):
		if current_url in visited:
			return {"success": false, "error": "Redirect loop detected at %s" % current_url}
		visited.append(current_url)
		
		var response: Dictionary = await _request_with_retry(current_url)
		if not response.get("success", false):
			return response
		
		var code: int = int(response.get("code", 0))
		if code >= 300 and code < 400:
			var location: String = str(response.get("location", "")).strip_edges()
			if location.is_empty():
				return {"success": false, "error": "HTTP %d redirect without Location header." % code}
			
			var next_url: String = _resolve_url(current_url, location)
			if next_url.is_empty():
				return {"success": false, "error": "Invalid redirect Location: %s" % location}
			
			current_url = next_url
			continue
		
		response["url"] = current_url
		return response
	
	return {"success": false, "error": "Too many redirects (>%d)." % MAX_REDIRECTS}


# 带缓存与有限重试的单次请求
func _request_with_retry(p_url: String) -> Dictionary:
	var cached: Dictionary = _read_cache(p_url)
	if not cached.is_empty():
		return cached
	
	var last_error: String = "Unknown network error."
	
	for attempt in range(MAX_RETRIES + 1):
		var response: Dictionary = await _http_get(p_url)
		if response.get("success", false):
			_write_cache(p_url, response)
			return response
		
		last_error = str(response.get("error", "Unknown network error."))
		if not response.get("retryable", false):
			return response
		
		if attempt < MAX_RETRIES:
			await _sleep(0.4 * float(attempt + 1))
	
	return {"success": false, "error": last_error}


# 单次 HTTP GET（不跟随重定向，3xx 仅返回 Location）
func _http_get(p_url: String) -> Dictionary:
	var parsed: Dictionary = _parse_url(p_url)
	if parsed.is_empty():
		return {"success": false, "error": "Invalid URL: %s" % p_url, "retryable": false}
	
	var client := HTTPClient.new()
	var tls_options: TLSOptions = TLSOptions.client() if parsed["https"] else null
	var error: Error = client.connect_to_host(parsed["host"], parsed["port"], tls_options)
	if error != OK:
		client.close()
		return {"success": false, "error": "Connection init failed (%d) for %s" % [error, p_url], "retryable": true}
	
	# 阶段 1：DNS + TCP + TLS
	if not await _poll_while_status_in(client, [HTTPClient.STATUS_CONNECTING, HTTPClient.STATUS_RESOLVING], CONNECT_TIMEOUT):
		client.close()
		return {"success": false, "error": "Connection timeout for %s" % p_url, "retryable": true}
	
	var status: int = client.get_status()
	if status != HTTPClient.STATUS_CONNECTED:
		client.close()
		return {
			"success": false,
			"error": "Connection failed (%s) for %s" % [_status_name(status), p_url],
			"retryable": true
		}
	
	# 阶段 2：发送请求并等待响应头
	var headers: PackedStringArray = [
		"User-Agent: " + BROWSER_UA,
		"Accept: text/html,application/xhtml+xml,application/json;q=0.9,text/plain;q=0.8,*/*;q=0.7",
		"Accept-Language: en-US,en;q=0.9",
		"Accept-Encoding: gzip, deflate, br",
	]
	
	error = client.request(HTTPClient.METHOD_GET, parsed["path"], headers)
	if error != OK:
		client.close()
		return {"success": false, "error": "Request failed (%d) for %s" % [error, p_url], "retryable": true}
	
	if not await _poll_while_status_in(client, [HTTPClient.STATUS_REQUESTING], HEADER_TIMEOUT):
		client.close()
		return {"success": false, "error": "Request timeout for %s" % p_url, "retryable": true}
	
	var code: int = client.get_response_code()
	var response_headers: PackedStringArray = client.get_response_headers()
	var content_type: String = _get_header(response_headers, "content-type")
	var content_encoding: String = _get_header(response_headers, "content-encoding")
	
	# 3xx：只取 Location，不读 body
	if code >= 300 and code < 400:
		var location: String = _get_header(response_headers, "location")
		client.close()
		return {"success": true, "code": code, "location": location}
	
	if code < 200 or code >= 300:
		client.close()
		return {
			"success": false,
			"error": "HTTP %d for %s" % [code, p_url],
			"retryable": code >= 500
		}
	
	# 预检声明长度，避免无谓的大对象读取
	var declared_length: int = int(_get_header(response_headers, "content-length"))
	if declared_length > MAX_BODY_BYTES:
		client.close()
		return {
			"success": false,
			"error": "Response body exceeds the %d bytes limit for %s" % [MAX_BODY_BYTES, p_url],
			"retryable": false
		}
	
	# 阶段 3：读取正文（带大小上限与超时）
	var raw_bytes := PackedByteArray()
	var elapsed: float = 0.0
	
	while client.get_status() == HTTPClient.STATUS_BODY:
		client.poll()
		var chunk: PackedByteArray = client.read_response_body_chunk()
		if not chunk.is_empty():
			if raw_bytes.size() + chunk.size() > MAX_BODY_BYTES:
				client.close()
				return {
					"success": false,
					"error": "Response body exceeds the %d bytes limit for %s" % [MAX_BODY_BYTES, p_url],
					"retryable": false
				}
			
			raw_bytes.append_array(chunk)
		
		if client.get_status() == HTTPClient.STATUS_BODY:
			await _sleep(POLL_DELAY)
			
			elapsed += POLL_DELAY
			if elapsed >= BODY_TIMEOUT:
				client.close()
				return {"success": false, "error": "Response body read timeout for %s" % p_url, "retryable": true}
	
	client.close()
	
	# 阶段 4：解压 + 字符集解码
	var decompressed: Dictionary = _decompress_body(raw_bytes, content_encoding)
	if not decompressed.get("ok", false):
		return {
			"success": false,
			"error": "%s for %s" % [str(decompressed.get("error", "Failed to decompress response body.")), p_url],
			"retryable": false
		}
	
	var payload: PackedByteArray = decompressed.get("data", PackedByteArray())
	var charset: String = _detect_charset(payload, content_type)
	
	return {
		"success": true,
		"code": code,
		"body": _decode_body(payload, charset),
		"content_type": content_type,
	}


# 轮询直至状态离开 p_wait_states；返回 true 表示正常退出，false 表示超时
func _poll_while_status_in(p_client: HTTPClient, p_wait_states: Array, p_timeout: float) -> bool:
	var elapsed: float = 0.0
	
	while p_client.get_status() in p_wait_states:
		p_client.poll()
		if not p_client.get_status() in p_wait_states:
			return true
		
		await _sleep(POLL_DELAY)
		elapsed += POLL_DELAY
		
		if elapsed >= p_timeout:
			return false
	
	return true


# 解析重定向 / 链接用的绝对 URL
func _resolve_url(p_base: String, p_reference: String) -> String:
	var reference: String = p_reference.strip_edges()
	if reference.is_empty():
		return ""
	if reference.begins_with("http://") or reference.begins_with("https://"):
		return reference
	if reference.begins_with("//"):
		var scheme: String = p_base.get_slice(":", 0)
		if scheme.is_empty():
			scheme = "https"
		return scheme + ":" + reference
	
	if p_base.is_empty():
		return reference
	
	var parsed_base: Dictionary = _parse_url(p_base)
	if parsed_base.is_empty():
		return reference
	
	var base_scheme: String = "https" if parsed_base["https"] else "http"
	var authority: String = parsed_base["authority"]
	if reference.begins_with("#"):
		return "%s://%s%s" % [base_scheme, authority, parsed_base["path"].get_slice("#", 0)]
	if reference.begins_with("/"):
		return "%s://%s%s" % [base_scheme, authority, reference]
	
	var base_path: String = parsed_base["path"].get_slice("?", 0)
	if reference.begins_with("?"):
		return "%s://%s%s%s" % [base_scheme, authority, base_path, reference]
	
	var last_slash: int = base_path.rfind("/")
	var directory: String = base_path.substr(0, last_slash + 1) if last_slash != -1 else "/"
	
	return "%s://%s%s%s" % [base_scheme, authority, directory, reference]


# 解析 URL（支持端口 / query / fragment）
func _parse_url(p_url: String) -> Dictionary:
	var url: String = p_url.strip_edges()
	if not url.begins_with("http://") and not url.begins_with("https://"):
		url = "https://" + url
	
	var is_https: bool = url.begins_with("https://")
	var remainder: String = url.trim_prefix("http://").trim_prefix("https://")
	
	# 剥离 fragment
	var hash_index: int = remainder.find("#")
	if hash_index != -1:
		remainder = remainder.substr(0, hash_index)
	
	# 分离 host 与 path（path 保留 query string）
	var path: String = "/"
	var slash_index: int = remainder.find("/")
	if slash_index != -1:
		path = remainder.substr(slash_index)
		remainder = remainder.substr(0, slash_index)
	
	# 分离端口
	var authority: String = remainder
	var port: int = 443 if is_https else 80
	var colon_index: int = remainder.rfind(":")
	if colon_index != -1:
		var port_text: String = remainder.substr(colon_index + 1)
		if port_text.is_valid_int():
			remainder = remainder.substr(0, colon_index)
			port = port_text.to_int()
	
	if remainder.is_empty():
		return {}
	
	return {"host": remainder, "port": port, "path": path, "https": is_https, "authority": authority}


# --- Private Functions: Decoding ---

# 按 Content-Encoding 逆序解压（支持 gzip / deflate / br）
# 返回 {ok: bool, data: PackedByteArray, error: String}
func _decompress_body(p_data: PackedByteArray, p_content_encoding: String) -> Dictionary:
	if p_data.is_empty() or p_content_encoding.is_empty():
		return {"ok": true, "data": p_data, "error": ""}
	
	var encodings: PackedStringArray = p_content_encoding.to_lower().split(",", false)
	var result: PackedByteArray = p_data
	
	for index in range(encodings.size() - 1, -1, -1):
		var encoding: String = encodings[index].strip_edges()
		var mode: int = -1
		match encoding:
			"gzip", "x-gzip":
				mode = FileAccess.COMPRESSION_GZIP
			"br":
				mode = FileAccess.COMPRESSION_BROTLI
			"deflate":
				mode = FileAccess.COMPRESSION_DEFLATE
		
		if mode == -1:
			continue
		
		# 有的服务器声明了 gzip 却发送明文：魔数不符时按未压缩继续，免得白解一次
		if encoding in ["gzip", "x-gzip"] and not _has_gzip_magic(result):
			continue
		
		var decoded: PackedByteArray = result.decompress_dynamic(MAX_BODY_BYTES, mode)
		if decoded.is_empty():
			# 解压失败：若原始数据看起来就是文本（服务器谎报压缩），按未压缩继续
			if index == encodings.size() - 1 and _looks_like_plain_text(result):
				break
			
			# 不能把压缩字节交给文本解码器：那会刷出大量 "Unicode parsing error"
			return {
				"ok": false,
				"data": PackedByteArray(),
				"error": "Failed to decompress response body (Content-Encoding: %s)" % p_content_encoding
			}
		
		result = decoded
	
	return {"ok": true, "data": result, "error": ""}


# 是否为 gzip 魔数（0x1F 0x8B）
func _has_gzip_magic(p_data: PackedByteArray) -> bool:
	return p_data.size() >= 2 and p_data[0] == 0x1F and p_data[1] == 0x8B


# 粗略判断字节流是否像未压缩的文本（解压失败时的回退判定，避免把二进制喂给文本解码器）
func _looks_like_plain_text(p_bytes: PackedByteArray) -> bool:
	var length: int = mini(p_bytes.size(), 1024)
	if length <= 0:
		return false
	
	var control_count: int = 0
	for index in length:
		var byte: int = p_bytes[index]
		if byte == 0:
			return false
		if byte < 0x09 or (byte > 0x0D and byte < 0x20 and byte != 0x1B):
			control_count += 1
	
	return control_count * 20 < length


# 字符集嗅探：Content-Type → BOM → <meta charset> → 默认 UTF-8
func _detect_charset(p_bytes: PackedByteArray, p_content_type: String) -> String:
	var from_header: String = _extract_charset(p_content_type)
	if not from_header.is_empty():
		return from_header
	
	if p_bytes.size() >= 3 and p_bytes[0] == 0xEF and p_bytes[1] == 0xBB and p_bytes[2] == 0xBF:
		return "utf-8"
	if p_bytes.size() >= 2 and p_bytes[0] == 0xFF and p_bytes[1] == 0xFE:
		return "utf-16le"
	if p_bytes.size() >= 2 and p_bytes[0] == 0xFE and p_bytes[1] == 0xFF:
		return "utf-16be"
	
	# HTML meta 嗅探：前 8KB（各主流编码的 ASCII 区段兼容）；
	# 遇到 NUL 即截断，避免把二进制数据交给 get_string_from_ascii()
	var head_length: int = mini(p_bytes.size(), META_SNIFF_BYTES)
	var head_bytes: PackedByteArray = p_bytes.slice(0, head_length)
	var nul_index: int = head_bytes.find(0)
	if nul_index != -1:
		head_bytes = head_bytes.slice(0, nul_index)
	
	var head_text: String = head_bytes.get_string_from_ascii().to_lower()
	var from_meta: String = _extract_meta_charset(head_text)
	if not from_meta.is_empty():
		return from_meta
	
	return "utf-8"


# 从 "charset=xxx" 片段中取出编码名
func _extract_charset(p_text: String) -> String:
	var index: int = p_text.to_lower().find("charset")
	if index == -1:
		return ""
	
	var cursor: int = index + 7
	var length: int = p_text.length()
	
	while cursor < length and (p_text[cursor] == " " or p_text[cursor] == "\t"):
		cursor += 1
	
	if cursor < length and p_text[cursor] == "=":
		cursor += 1
	
	while cursor < length and (p_text[cursor] == " " or p_text[cursor] == "\t"):
		cursor += 1
	
	var quote: String = ""
	if cursor < length and (p_text[cursor] == "\"" or p_text[cursor] == "'"):
		quote = p_text[cursor]
		cursor += 1
	
	var start: int = cursor
	while cursor < length:
		var character: String = p_text[cursor]
		if quote.is_empty():
			if character in [";", ">", " ", "\t", "\"", "'", "/"]:
				break
		elif character == quote:
			break
		cursor += 1
	
	return p_text.substr(start, cursor - start).strip_edges()


# 从 <meta> 标签中取出声明的字符集，避免命中脚本 / 链接里的 "charset" 字样
# 支持 <meta charset="gbk"> 与 <meta http-equiv="Content-Type" content="text/html; charset=gbk">
func _extract_meta_charset(p_head_text: String) -> String:
	var charset_reg := RegEx.new()
	charset_reg.compile("(?i)<meta[^>]*?charset\\s*=\\s*[\"']?\\s*([a-z0-9][a-z0-9_\\-]*)")
	var matched: RegExMatch = charset_reg.search(p_head_text)
	if matched == null:
		return ""
	
	return matched.get_string(1).strip_edges()


# 按编码名解码字节流
func _decode_body(p_bytes: PackedByteArray, p_charset: String) -> String:
	if p_bytes.is_empty():
		return ""
	
	var charset: String = p_charset.strip_edges().to_lower().trim_prefix("\"").trim_suffix("\"")
	if charset.is_empty():
		charset = "utf-8"
	
	# UTF-16 必须先按码元解码：_strip_nul_bytes() 会破坏它的字节对
	if charset in ["utf-16", "utf-16le", "utf-16be", "utf16"]:
		var utf16_text: String = _decode_utf16(p_bytes, charset == "utf-16be")
		return utf16_text if not utf16_text.is_empty() else _decode_utf8(_strip_nul_bytes(p_bytes))
	
	# 文本里不会出现 NUL：保留它会让解码器打印 "Unexpected NUL character" 并截断后续内容
	var data: PackedByteArray = _strip_nul_bytes(p_bytes)
	
	match charset:
		"utf-8", "utf8":
			return _decode_utf8(data)
		"us-ascii", "ascii":
			return data.get_string_from_ascii()
		"iso-8859-1", "iso8859-1", "latin1", "latin-1":
			# Godot 的 ASCII 解码即为 latin-1 的逐字节映射
			return data.get_string_from_ascii()
	
	# 其余编码交给系统多字节解码（Windows 用 .NET 代码页名，Linux/macOS 走 libiconv 名）
	for candidate in _multibyte_names(charset):
		var decoded: String = data.get_string_from_multibyte_char(candidate)
		if not decoded.is_empty():
			return decoded
	
	return _decode_utf8(data)


# UTF-8 解码：先校验字节合法才调用 get_string_from_utf8()
# （遇到非法序列时它会为每一处打印 "Unicode parsing error ..."，并把字节替换成 U+FFFD）
# 非法时：零星坏字节 → 替换成 '?' 后按 UTF-8 解码；大量坏字节 → 按 GB18030 / Latin-1 兜底
func _decode_utf8(p_bytes: PackedByteArray) -> String:
	if p_bytes.is_empty():
		return ""
	
	if _is_valid_utf8(p_bytes):
		return p_bytes.get_string_from_utf8().trim_prefix("\uFEFF")
	
	var repaired: Dictionary = _repair_utf8(p_bytes)
	var invalid_bytes: int = int(repaired["invalid"])
	
	# 主体是合法 UTF-8，只有零星坏字节（服务端截断等）：保持 UTF-8，坏字节换成 '?'
	if invalid_bytes * 20 <= p_bytes.size():
		var sanitized: PackedByteArray = repaired["data"]
		return sanitized.get_string_from_utf8().trim_prefix("\uFEFF")
	
	# 大量非法字节：多半是未声明编码的 GBK / GB18030 页面
	if _looks_like_gbk(p_bytes):
		var gb_text: String = p_bytes.get_string_from_multibyte_char("GB18030")
		if not gb_text.is_empty():
			return gb_text
	
	# 最终兜底：Latin-1 逐字节映射，不产生任何解析错误（可能乱码，但不会刷屏）
	return p_bytes.get_string_from_ascii()


# 严格校验 UTF-8 字节序列（Unicode 标准的 well-formed 规则）
func _is_valid_utf8(p_bytes: PackedByteArray) -> bool:
	var size: int = p_bytes.size()
	var index: int = 0
	
	while index < size:
		if p_bytes[index] <= 0x7F:
			index += 1
			continue
		
		var sequence_length: int = _utf8_sequence_length(p_bytes, index)
		if sequence_length == 0:
			return false
		
		index += sequence_length
	
	return true


# 读取 p_index 处一个合法 UTF-8 序列的长度；非法时返回 0
func _utf8_sequence_length(p_bytes: PackedByteArray, p_index: int) -> int:
	var size: int = p_bytes.size()
	var first: int = p_bytes[p_index]
	
	if first <= 0x7F:
		return 1
	
	var sequence_length: int = 0
	var second_min: int = 0x80
	var second_max: int = 0xBF
	
	if first >= 0xC2 and first <= 0xDF:
		sequence_length = 2
	elif first == 0xE0:
		sequence_length = 3
		second_min = 0xA0
	elif (first >= 0xE1 and first <= 0xEC) or first == 0xEE or first == 0xEF:
		sequence_length = 3
	elif first == 0xED:
		sequence_length = 3
		second_max = 0x9F
	elif first == 0xF0:
		sequence_length = 4
		second_min = 0x90
	elif first >= 0xF1 and first <= 0xF3:
		sequence_length = 4
	elif first == 0xF4:
		sequence_length = 4
		second_max = 0x8F
	else:
		# 0x80–0xBF 是游离的续字节，0xC0/0xC1 是 overlong 前导，0xF5–0xFF 超出 Unicode 范围
		return 0
	
	if p_index + sequence_length > size:
		return 0
	
	var second: int = p_bytes[p_index + 1]
	if second < second_min or second > second_max:
		return 0
	
	for offset in range(2, sequence_length):
		var continuation: int = p_bytes[p_index + offset]
		if continuation < 0x80 or continuation > 0xBF:
			return 0
	
	return sequence_length


# 修复 UTF-8 字节流：合法序列原样保留，非法字节逐个替换为 '?'，返回 {data, invalid}
func _repair_utf8(p_bytes: PackedByteArray) -> Dictionary:
	var size: int = p_bytes.size()
	var data: PackedByteArray = PackedByteArray()
	data.resize(size)
	var write_index: int = 0
	var invalid_count: int = 0
	var index: int = 0
	
	while index < size:
		var first: int = p_bytes[index]
		if first <= 0x7F:
			data[write_index] = first
			write_index += 1
			index += 1
			continue
		
		var sequence_length: int = _utf8_sequence_length(p_bytes, index)
		if sequence_length == 0:
			data[write_index] = 0x3F
			write_index += 1
			invalid_count += 1
			index += 1
			continue
		
		for offset in sequence_length:
			data[write_index + offset] = p_bytes[index + offset]
		
		write_index += sequence_length
		index += sequence_length
	
	return {"data": data.slice(0, write_index), "invalid": invalid_count}


# 去掉字节流中的 NUL：HTML 文本不需要 NUL，保留它会让解码器报
# "Unexpected NUL character" 并截断后续内容
func _strip_nul_bytes(p_bytes: PackedByteArray) -> PackedByteArray:
	if p_bytes.find(0) == -1:
		return p_bytes
	
	var cleaned: PackedByteArray = PackedByteArray()
	cleaned.resize(p_bytes.size())
	var write_index: int = 0
	for byte in p_bytes:
		if byte != 0:
			cleaned[write_index] = byte
			write_index += 1
	
	return cleaned.slice(0, write_index)


# 粗略判断字节流是否符合 GBK / GB18030 的字节结构
# 用于非法 UTF-8 内容的中文编码兜底（Windows-125x 等单字节编码会在此被排除）
func _looks_like_gbk(p_bytes: PackedByteArray) -> bool:
	var size: int = p_bytes.size()
	var index: int = 0
	var multibyte_count: int = 0
	
	while index < size:
		var first: int = p_bytes[index]
		if first <= 0x7F:
			index += 1
			continue
		if first < 0x81 or first > 0xFE or index + 1 >= size:
			return false
		
		var second: int = p_bytes[index + 1]
		if second >= 0x40 and second <= 0xFE and second != 0x7F:
			multibyte_count += 1
			index += 2
			continue
		
		# GB18030 四字节形式：0x81-0xFE、0x30-0x39、0x81-0xFE、0x30-0x39
		if second >= 0x30 and second <= 0x39 and index + 3 < size:
			var third: int = p_bytes[index + 2]
			var fourth: int = p_bytes[index + 3]
			if third >= 0x81 and third <= 0xFE and fourth >= 0x30 and fourth <= 0x39:
				multibyte_count += 1
				index += 4
				continue
		
		return false
	
	return multibyte_count > 0


# UTF-16 解码：先校验码元（含代理对），非法时不调用 get_string_from_utf16()
# （它会为非法代理对打印 "Unpaired lead/trail surrogate" 错误）
func _decode_utf16(p_bytes: PackedByteArray, p_is_big_endian: bool) -> String:
	var data: PackedByteArray = p_bytes
	var has_bom: bool = data.size() >= 2 and (
		(data[0] == 0xFF and data[1] == 0xFE) or (data[0] == 0xFE and data[1] == 0xFF)
	)
	
	if p_is_big_endian and not has_bom:
		# get_string_from_utf16() 缺少 BOM 时按小端解码，大端数据先交换字节序
		data = data.duplicate()
		data.bswap16()
	
	var is_big_endian: bool = data.size() >= 2 and data[0] == 0xFE and data[1] == 0xFF
	if not _is_valid_utf16(data, is_big_endian):
		return ""
	
	return data.get_string_from_utf16().trim_prefix("\uFEFF")


# 校验 UTF-16 字节序列：长度为偶数、代理对必须成对出现、不允许 NUL 码元
func _is_valid_utf16(p_bytes: PackedByteArray, p_big_endian: bool) -> bool:
	var size: int = p_bytes.size()
	if size < 2 or size % 2 != 0:
		return false
	
	var index: int = 0
	while index < size:
		var unit: int = _read_utf16_unit(p_bytes, index, p_big_endian)
		if unit == 0:
			return false
		if unit >= 0xD800 and unit <= 0xDBFF:
			# 高代理码元后必须紧跟低代理码元
			if index + 3 >= size:
				return false
			var next: int = _read_utf16_unit(p_bytes, index + 2, p_big_endian)
			if next < 0xDC00 or next > 0xDFFF:
				return false
			index += 4
			continue
		if unit >= 0xDC00 and unit <= 0xDFFF:
			return false
		index += 2
	
	return true


# 按指定字节序读取一个 UTF-16 码元
func _read_utf16_unit(p_bytes: PackedByteArray, p_index: int, p_big_endian: bool) -> int:
	if p_big_endian:
		return (p_bytes[p_index] << 8) | p_bytes[p_index + 1]
	
	return p_bytes[p_index] | (p_bytes[p_index + 1] << 8)


# 常见编码 → 系统解码器可识别的名称候选序列
func _multibyte_names(p_charset: String) -> Array[String]:
	match p_charset:
		"gb2312", "gbk", "gb18030", "cp936", "ms936", "x-gbk":
			return ["GBK", "GB2312", "GB18030", "CP936", "936"] as Array[String]
		"big5", "big-5", "cp950":
			return ["BIG5", "BIG-5", "CP950", "950"] as Array[String]
		"shift_jis", "shift-jis", "sjis", "x-sjis", "cp932":
			return ["SHIFT_JIS", "SHIFT-JIS", "CP932", "932"] as Array[String]
		"euc-jp", "eucjp":
			return ["EUC-JP"] as Array[String]
		"euc-kr", "euckr", "cp949":
			return ["EUC-KR", "CP949", "949"] as Array[String]
		"windows-1251", "cp1251":
			return ["windows-1251", "CP1251"] as Array[String]
		"windows-1252", "cp1252":
			return ["windows-1252", "CP1252"] as Array[String]
	
	return [p_charset.to_upper()] as Array[String]


# --- Private Functions: Content Location ---

# 定位正文节点：优先用户选择器，其次语义容器，最后候选打分选优
func _locate_content(p_document: GAC_AIChatHtmlDocument, p_selector: String) -> GAC_AIChatHtmlNode:
	if not p_selector.is_empty():
		var matched: GAC_AIChatHtmlNode = p_document.query_selector(p_selector)
		if matched != null:
			return matched
	
	# 语义容器（role=main / main / article）优先级高于打分：只要文本量足够就直接采用，
	# 否则 <body> 会凭"文本量更大"胜出，把侧栏导航一起带进正文
	var preferred: GAC_AIChatHtmlNode = _find_preferred_content(p_document)
	if preferred != null:
		return preferred
	
	var best: GAC_AIChatHtmlNode = null
	var best_score: float = -1.0
	for node in p_document.walk_elements():
		if not _is_content_candidate(node):
			continue
		var score: float = _score_candidate(node)
		if score > best_score:
			best_score = score
			best = node
	
	return best


# 查找语义正文容器：按 role=main → main → article 的优先级，返回首个文本量达标的节点
# 单次遍历完成（walk_elements 只分配一次整树数组），避免三次 query_selector 各自的
# 选择器编译与整树遍历。判定语义与 query_selector("[role=main]") / ("main") / ("article") 等价。
func _find_preferred_content(p_document: GAC_AIChatHtmlDocument) -> GAC_AIChatHtmlNode:
	var candidates: Array[GAC_AIChatHtmlNode] = [null, null, null]
	
	for node in p_document.walk_elements():
		if candidates[0] == null and node.get_attribute("role") == "main":
			candidates[0] = node
		elif candidates[1] == null and node.tag_name == "main":
			candidates[1] = node
		elif candidates[2] == null and node.tag_name == "article":
			candidates[2] = node
		
		# 三类候选都已取到文档序首个节点，无需继续遍历
		if candidates[0] != null and candidates[1] != null and candidates[2] != null:
			break
	
	for candidate in candidates:
		if candidate == null:
			continue
		var stats: Dictionary = _measure_text(candidate)
		if int(stats["text_length"]) >= MIN_CANDIDATE_CHARS * 4:
			return candidate
	
	return null


# 是否为正文候选节点
func _is_content_candidate(p_node: GAC_AIChatHtmlNode) -> bool:
	if p_node.tag_name in CANDIDATE_TAGS:
		return true
	if p_node.get_attribute("role") == "main":
		return true
	
	var id_value: String = p_node.get_id().to_lower()
	if not id_value.is_empty() and _contains_candidate_keyword(id_value):
		return true
	
	var class_value: String = p_node.get_attribute("class").to_lower()
	return not class_value.is_empty() and _contains_candidate_keyword(class_value)


func _contains_candidate_keyword(p_value: String) -> bool:
	for keyword in CANDIDATE_KEYWORDS:
		if p_value.find(keyword) != -1:
			return true
	
	return false


# 候选打分：文本量 × (1 - 链接密度) + 段落数奖励
func _score_candidate(p_node: GAC_AIChatHtmlNode) -> float:
	var stats: Dictionary = _measure_text(p_node)
	var text_length: int = stats["text_length"]
	if text_length <= 0:
		return 0.0
	
	var link_density: float = float(stats["link_length"]) / float(text_length)
	var score: float = float(text_length) * (1.0 - minf(link_density, MAX_LINK_DENSITY))
	score += float(mini(stats["paragraph_count"], MAX_PARAGRAPHS_SCORED)) * PARAGRAPH_BONUS
	
	if text_length < MIN_CANDIDATE_CHARS:
		score *= 0.2
	
	return score


# 单次遍历统计：文本长度、链接文本长度、段落数
func _measure_text(p_node: GAC_AIChatHtmlNode) -> Dictionary:
	var stats: Dictionary = {"text_length": 0, "link_length": 0, "paragraph_count": 0}
	_measure_text_into(p_node, false, stats)
	return stats


func _measure_text_into(p_node: GAC_AIChatHtmlNode, p_in_link: bool, p_stats: Dictionary) -> void:
	for child in p_node.children:
		if child.is_text():
			var chars: int = child.text.strip_edges().length()
			p_stats["text_length"] = int(p_stats["text_length"]) + chars
			if p_in_link:
				p_stats["link_length"] = int(p_stats["link_length"]) + chars
		elif child.is_element():
			if child.tag_name == "p":
				p_stats["paragraph_count"] = int(p_stats["paragraph_count"]) + 1
			_measure_text_into(child, p_in_link or child.tag_name == "a", p_stats)


# --- Private Functions: Link Block Filter ---

# 剔除正文节点内"几乎全是链接"的容器块（导航 / 相关推荐 / 页脚等）
# 先做一次自底向上的文本统计，再按缓存结果单次遍历剪枝，整体 O(n)
func _prune_link_blocks(p_content_node: GAC_AIChatHtmlNode) -> void:
	var stats: Dictionary = {}
	_collect_text_stats(p_content_node, false, stats)
	
	# 正文本身就是链接列表（目录页 / 列表页）时不过滤，避免把正文清空
	if _link_density_of(stats.get(p_content_node, {})) >= MAX_CONTENT_LINK_DENSITY:
		return
	
	_prune_link_blocks_recursive(p_content_node, stats)


# 自底向上统计每个节点的 {text_length, link_length, link_count}，结果缓存在 p_stats
func _collect_text_stats(p_node: GAC_AIChatHtmlNode, p_in_link: bool, p_stats: Dictionary) -> Dictionary:
	var text_length: int = 0
	var link_length: int = 0
	var link_count: int = 0
	
	for child in p_node.children:
		if child.is_text():
			var chars: int = child.text.strip_edges().length()
			text_length += chars
			if p_in_link:
				link_length += chars
		elif child.is_element():
			var is_link: bool = child.tag_name == "a"
			if is_link and not child.get_attribute("href").is_empty():
				link_count += 1
			
			var child_stats: Dictionary = _collect_text_stats(child, p_in_link or is_link, p_stats)
			text_length += int(child_stats["text_length"])
			link_length += int(child_stats["link_length"])
			link_count += int(child_stats["link_count"])
	
	var entry: Dictionary = {
		"text_length": text_length,
		"link_length": link_length,
		"link_count": link_count,
	}
	
	p_stats[p_node] = entry
	return entry


# 链接文本占比；文本为空时返回 0
func _link_density_of(p_entry: Dictionary) -> float:
	var text_length: int = int(p_entry.get("text_length", 0))
	if text_length <= 0:
		return 0.0
	
	return float(p_entry.get("link_length", 0)) / float(text_length)


# 是否"几乎全是链接"的容器块
func _is_link_dominated(p_entry: Dictionary) -> bool:
	if int(p_entry.get("text_length", 0)) < MIN_BLOCK_CHARS:
		return false
	if int(p_entry.get("link_count", 0)) < MIN_BLOCK_LINK_COUNT:
		return false
	
	return _link_density_of(p_entry) >= MIN_BLOCK_LINK_DENSITY


# 按缓存的文本统计剪枝；命中即摘除整棵子树，不再下探
func _prune_link_blocks_recursive(p_node: GAC_AIChatHtmlNode, p_stats: Dictionary) -> void:
	var index: int = 0
	while index < p_node.children.size():
		var child: GAC_AIChatHtmlNode = p_node.children[index]
		if child.is_element():
			var entry: Dictionary = p_stats.get(child, {})
			if _is_link_dominated(entry):
				child.remove()
				continue  # 当前下标已被新元素占据，不递增
			_prune_link_blocks_recursive(child, p_stats)
		index += 1


# --- Private Functions: Text Extraction ---

# 提取 <base href>，缺失时回退文档 URL
func _find_base_url(p_document: GAC_AIChatHtmlDocument, p_fallback: String) -> String:
	for node in p_document.walk_elements():
		if node.tag_name != "base":
			continue
		var href: String = node.get_attribute("href").strip_edges()
		if not href.is_empty():
			var resolved: String = _resolve_url(p_fallback, href)
			return resolved if not resolved.is_empty() else p_fallback
	
	return p_fallback


# 提取节点下的全部文本
func _extract_text(p_node: GAC_AIChatHtmlNode, p_keep_links: bool, p_base_url: String) -> String:
	var parts: Array[String] = []
	_extract_into(p_node, p_keep_links, p_base_url, parts)
	return "\n".join(parts)


func _extract_into(p_node: GAC_AIChatHtmlNode, p_keep_links: bool, p_base_url: String, p_parts: Array[String]) -> void:
	var line_pieces: Array[String] = []
	
	for child in p_node.children:
		if child.is_text():
			_append_inline_piece(line_pieces, _inline_text(child.text))
			continue
		if not child.is_element():
			continue
		
		var tag: String = child.tag_name
		if tag == "br":
			_flush_inline(p_parts, line_pieces)
			continue
		if tag == "tr":
			_flush_inline(p_parts, line_pieces)
			_append_table_row(child, p_keep_links, p_base_url, p_parts)
			continue
		if tag == "a" and p_keep_links:
			_append_inline_link(child, p_keep_links, p_base_url, line_pieces)
			continue
		if tag == "li":
			_flush_inline(p_parts, line_pieces)
			var item_text: String = _extract_child_text(child, p_keep_links, p_base_url)
			if not item_text.is_empty():
				p_parts.append("- " + item_text)
			continue
		if tag == "img":
			var alt: String = child.get_attribute("alt").strip_edges()
			if not alt.is_empty():
				_append_inline_piece(line_pieces, " [Image: %s] " % alt)
			continue
		if tag == "td" or tag == "th":
			_flush_inline(p_parts, line_pieces)
			var cell_text: String = _extract_child_text(child, p_keep_links, p_base_url).replace("\n", " ")
			if not cell_text.is_empty():
				p_parts.append(cell_text)
			continue
		
		if tag in BLOCK_TAGS:
			_flush_inline(p_parts, line_pieces)
			_extract_into(child, p_keep_links, p_base_url, p_parts)
			continue
		
		# 行内元素：与相邻文本拼在同一行，仅块级边界换行
		_collect_inline(child, p_keep_links, p_base_url, line_pieces)
	
	_flush_inline(p_parts, line_pieces)


# 行内文本归一化：换行统一成空格（其余空白交给 _shrink_whitespace 折叠）
func _inline_text(p_text: String) -> String:
	return p_text.replace("\r\n", " ").replace("\r", " ").replace("\n", " ")


# 递归收集行内子树的文本片段；行内元素内嵌的块级子元素仍保留换行边界
func _collect_inline(p_node: GAC_AIChatHtmlNode, p_keep_links: bool, p_base_url: String, p_pieces: Array[String]) -> void:
	for child in p_node.children:
		if child.is_text():
			_append_inline_piece(p_pieces, _inline_text(child.text))
			continue
		if not child.is_element():
			continue
		
		var tag: String = child.tag_name
		if tag == "br":
			_append_inline_piece(p_pieces, " ")
			continue
		if tag == "img":
			var alt: String = child.get_attribute("alt").strip_edges()
			if not alt.is_empty():
				_append_inline_piece(p_pieces, " [Image: %s] " % alt)
			continue
		if tag == "a" and p_keep_links:
			_append_inline_link(child, p_keep_links, p_base_url, p_pieces)
			continue
		
		# 行内元素内嵌的块级元素（如整张卡片被 <a> 包住）：保留换行边界，
		# 避免标题与正文、相邻卡片之间无空白时粘连
		if tag in BLOCK_TAGS:
			_append_line_break(p_pieces)
			_collect_inline(child, p_keep_links, p_base_url, p_pieces)
			_append_line_break(p_pieces)
			continue
		
		_collect_inline(child, p_keep_links, p_base_url, p_pieces)


# 追加一个行内链接片段："内文 (绝对URL)"
func _append_inline_link(p_node: GAC_AIChatHtmlNode, p_keep_links: bool, p_base_url: String, p_pieces: Array[String]) -> void:
	var inner_pieces: Array[String] = []
	_collect_inline(p_node, p_keep_links, p_base_url, inner_pieces)
	var inner: String = "".join(inner_pieces).strip_edges()
	if inner.is_empty():
		return
	
	var href: String = p_node.get_attribute("href").strip_edges()
	if href.is_empty():
		_append_inline_piece(p_pieces, inner)
		return
	
	_append_inline_piece(p_pieces, "%s (%s)" % [inner, _resolve_url(p_base_url, href)])


# 追加行内片段：相邻两侧都是 ASCII 字母/数字且源 HTML 没有空白分隔时补一个空格，
# 避免 "Download Latest4.8What's new" 这类标签相邻导致的粘连
func _append_inline_piece(p_pieces: Array[String], p_piece: String) -> void:
	if p_piece.is_empty():
		return
	
	if not p_pieces.is_empty():
		var previous: String = p_pieces[p_pieces.size() - 1]
		if not previous.is_empty() and _is_ascii_word_char(previous[previous.length() - 1]) and _is_ascii_word_char(p_piece[0]):
			p_pieces.append(" ")
	
	p_pieces.append(p_piece)


# 是否为 ASCII 字母或数字
func _is_ascii_word_char(p_char: String) -> bool:
	if p_char.is_empty():
		return false
	
	var code: int = p_char.unicode_at(0)
	return (code >= 0x30 and code <= 0x39) or (code >= 0x41 and code <= 0x5A) or (code >= 0x61 and code <= 0x7A)


# 在片段末尾补一个换行作为块级边界（末尾已有换行则不重复补）
func _append_line_break(p_pieces: Array[String]) -> void:
	if p_pieces.is_empty():
		return
	
	var last: String = p_pieces[p_pieces.size() - 1]
	if not last.ends_with("\n"):
		p_pieces.append("\n")


# 将累计的行内片段压成一行并追加到 p_parts（空行不落盘）
func _flush_inline(p_parts: Array[String], p_line_pieces: Array[String]) -> void:
	var line: String = "".join(p_line_pieces).strip_edges()
	p_line_pieces.clear()
	if not line.is_empty():
		p_parts.append(line)


# 表格行 → markdown 风格行；含 <th> 时补一行分隔线
func _append_table_row(p_row: GAC_AIChatHtmlNode, p_keep_links: bool, p_base_url: String, p_parts: Array[String]) -> void:
	var cells: Array[String] = []
	var has_header: bool = false
	
	for cell in p_row.children:
		if not cell.is_element():
			continue
		var is_header: bool = cell.tag_name == "th"
		if not is_header and cell.tag_name != "td":
			continue
		has_header = has_header or is_header
		cells.append(_extract_child_text(cell, p_keep_links, p_base_url).replace("\n", " ").strip_edges())
	
	if cells.is_empty():
		return
	
	p_parts.append("| " + " | ".join(cells) + " |")
	if has_header:
		var separators: Array[String] = []
		for _index in cells.size():
			separators.append("---")
		
		p_parts.append("| " + " | ".join(separators) + " |")


func _extract_child_text(p_node: GAC_AIChatHtmlNode, p_keep_links: bool, p_base_url: String) -> String:
	var parts: Array[String] = []
	_extract_into(p_node, p_keep_links, p_base_url, parts)
	return "\n".join(parts)


# --- Private Functions: Text post-processing ---

# 规整空白：行内空白（含各类 Unicode 空格）合并为单空格、去行首尾空白、连续空行压缩为一行
# 正则每次调用现编译：static 缓存会导致"改了模式却仍用旧模式"，这点开销不值得换
func _shrink_whitespace(p_text: String) -> String:
	var inline_space := RegEx.new()
	inline_space.compile("[" + BLANK_CHARS + "]+")
	var line_edges := RegEx.new()
	line_edges.compile("[" + BLANK_CHARS + "]*\\n[" + BLANK_CHARS + "]*")
	var blank_lines := RegEx.new()
	blank_lines.compile("(\\n){3,}")
	
	var result: String = p_text.replace("\r\n", "\n").replace("\r", "\n")
	result = inline_space.sub(result, " ", true)
	result = line_edges.sub(result, "\n", true)
	result = blank_lines.sub(result, "\n\n", true)
	return result.strip_edges()


# 文本截断
func _truncate(p_text: String, p_max_length: int) -> String:
	if p_text.length() > p_max_length:
		return p_text.left(p_max_length) + "\n\n[...truncated at %d characters]" % p_max_length
	
	return p_text


# --- Private Functions: Utilities ---

# 响应类型分类：html / text / pdf / image
func _classify_content_type(p_content_type: String) -> String:
	var content_type: String = p_content_type.to_lower()
	if content_type.is_empty():
		return "html"
	if content_type.find("xhtml") != -1:
		return "html"
	if content_type.find("json") != -1 or content_type.find("xml") != -1 or content_type.find("text/plain") != -1:
		return "text"
	if content_type.find("pdf") != -1:
		return "pdf"
	if content_type.find("image/") != -1:
		return "image"
	
	return "html"


# 正文为空 / 过短时的失败信息：携带状态码与预览，并区分"反爬"与"JS 渲染"两类原因
func _build_short_content_error(p_url: String, p_code: int, p_content_type: String, p_title: String, p_body: String, p_text: String) -> String:
	var type_text: String = p_content_type if not p_content_type.is_empty() else "unknown"
	var summary: String = "HTTP %d for %s — no readable content extracted (%d chars, content-type: %s)." % [
		p_code, p_url, p_text.length(), type_text
	]
	
	if not p_title.is_empty():
		summary += " Page title: \"%s\"." % p_title
	
	var preview: String = p_text.strip_edges()
	if not preview.is_empty():
		summary += " Extracted preview: \"%s\"." % preview.left(PREVIEW_CHARS)
	
	if _looks_like_antibot_page(p_title, p_body):
		return "Error: %s The response looks like an anti-bot / verification page, so this site blocks automated clients. Try another source or a URL that hosts the same content." % summary
	
	return "Error: %s The page body is likely rendered by JavaScript, or the content sits behind a login or paywall. Try another source or URL." % summary


# 标题或正文开头命中反爬特征标记即判定为风控页面（仅在失败路径调用，不会误伤正常抓取）
func _looks_like_antibot_page(p_title: String, p_body: String) -> bool:
	var haystack: String = p_title.to_lower() + " " + p_body.substr(0, 4096).to_lower()
	for marker in ANTIBOT_MARKERS:
		if haystack.find(marker) != -1:
			return true
	
	return false


# 读取响应头（大小写不敏感）
func _get_header(p_headers: PackedStringArray, p_name: String) -> String:
	var prefix: String = p_name.to_lower() + ":"
	for header in p_headers:
		if header.to_lower().begins_with(prefix):
			return header.substr(prefix.length()).strip_edges()
	
	return ""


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


# 主循环计时器等待（保持 await 可被编辑器主循环驱动）
func _sleep(p_seconds: float) -> void:
	var tree: SceneTree = Engine.get_main_loop() as SceneTree
	if tree == null:
		return
	
	await tree.create_timer(p_seconds).timeout


# --- Private Functions: Cache ---

func _read_cache(p_url: String) -> Dictionary:
	var entry: Dictionary = _fetch_cache.get(p_url, {})
	if entry.is_empty():
		return {}
	
	var age: float = Time.get_ticks_msec() / 1000.0 - float(entry.get("time", 0.0))
	if age > CACHE_TTL_SEC:
		_fetch_cache.erase(p_url)
		return {}
	
	return entry.get("response", {})


func _write_cache(p_url: String, p_response: Dictionary) -> void:
	if int(p_response.get("code", 0)) != 200:
		return
	
	var body: String = str(p_response.get("body", ""))
	if body.is_empty() or body.length() > CACHE_ENTRY_MAX_CHARS:
		return
	
	if _fetch_cache.size() >= CACHE_MAX_ENTRIES:
		_fetch_cache.clear()
	
	_fetch_cache[p_url] = {
		"time": Time.get_ticks_msec() / 1000.0,
		"response": p_response,
	}
