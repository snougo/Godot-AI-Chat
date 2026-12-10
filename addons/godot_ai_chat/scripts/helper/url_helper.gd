extends RefCounted

# URL 辅助工具
# 用于处理和规范化 API 端点 URL 的工具类。


# --- Constants ---

# 智谱通用 API 的默认补全路径（用户只填域名时使用）
const ZHIPU_DEFAULT_PATH: String = "/api/paas/v4/chat/completions"
# 智谱端点公共锚点：通用通道与 Coding Plan 通道都以 /paas 为版本段分界
const ZHIPU_ANCHOR: String = "/paas"
# 智谱版本段与对话补全端点名
const ZHIPU_VERSION_SEGMENT: String = "/v4"
const ZHIPU_CHAT_ENDPOINT: String = "/chat/completions"
# 计费通道别名：允许在设置面板里用短词切换通道，避免手打完整路径
const ZHIPU_ALIASES: Dictionary = {
	"api": "https://open.bigmodel.cn",
	"general": "https://open.bigmodel.cn",
	"coding": "https://open.bigmodel.cn/api/coding/paas/v4",
	"zai": "https://api.z.ai",
	"z.ai": "https://api.z.ai",
}


# --- Public Functions ---

# 规范化智谱 AI (ZhipuAI) 的 API 端点
# 同时兼容两套互不相通的计费通道，且不互相改写：
# - 通用 API:     https://open.bigmodel.cn/api/paas/v4/chat/completions
# - Coding Plan:  https://open.bigmodel.cn/api/coding/paas/v4/chat/completions
# - 海外站:       https://api.z.ai/api/paas/v4/chat/completions
# [param p_input_url]: 用户输入的 URL 或别名
# [return]: 完整的 chat/completions 端点
static func normalize_zhipu_url(p_input_url: String) -> String:
	var url: String = p_input_url.strip_edges()
	
	# 1. 别名展开（便于在设置面板里快速切换计费通道）
	var alias_key: String = url.to_lower()
	while alias_key.ends_with("/"):
		alias_key = alias_key.substr(0, alias_key.length() - 1)
	if ZHIPU_ALIASES.has(alias_key):
		url = ZHIPU_ALIASES[alias_key]
	
	# 2. 默认值兜底（用户留空 → 通用 API 通道）
	if url.is_empty():
		return "https://open.bigmodel.cn" + ZHIPU_DEFAULT_PATH
	
	# 3. 补全协议头
	if url.find("://") == -1:
		url = "https://" + url
	
	# 4. 去除末尾斜杠
	while url.ends_with("/"):
		url = url.substr(0, url.length() - 1)
	
	# 5. 已经是完整端点，原样返回
	if url.ends_with(ZHIPU_CHAT_ENDPOINT):
		return url
	
	# 6. 以 /paas 为锚点定位版本段
	var idx_paas: int = url.find(ZHIPU_ANCHOR)
	
	# 6.1 找不到 /paas：用户只填了域名（或其它残缺路径），默认补全通用通道
	if idx_paas == -1:
		return url + ZHIPU_DEFAULT_PATH
	
	# 6.2 保留 /paas 及其之前的所有路径段（含 /api/ 或 /api/coding/），
	#     只补版本段与端点名，从而同时支持通用通道与 Coding Plan 通道
	var prefix: String = url.substr(0, idx_paas + ZHIPU_ANCHOR.length())
	return prefix + ZHIPU_VERSION_SEGMENT + ZHIPU_CHAT_ENDPOINT


# 判断智谱端点所属的计费通道
# [param p_input_url]: 用户输入的 URL 或别名
# [return]: "Coding Plan" / "通用 API"（用于日志与排查额度扣费通道）
static func get_zhipu_billing_mode(p_input_url: String) -> String:
	var url: String = normalize_zhipu_url(p_input_url)
	if url.find("/coding/") != -1:
		return "Coding Plan"
	return "通用 API"


# 解析 URL 为结构化数据
# [param p_url]: 完整 URL 字符串
# [return]: {protocol: String, host: String, port: int, path: String}
static func parse_url(p_url: String) -> Dictionary:
	var protocol_pos: int = p_url.find("://")
	# 无协议头时显式指定协议，避免 protocol 为垃圾值导致 TLS 判定异常
	var protocol: String = p_url.substr(0, protocol_pos) if protocol_pos != -1 else "http"
	var rest: String = p_url.substr(protocol_pos + 3) if protocol_pos != -1 else p_url
	
	# 先剥离 fragment/query，避免 query 并入 host 导致 DNS 解析失败
	var frag_pos: int = rest.find("#")
	if frag_pos != -1:
		rest = rest.substr(0, frag_pos)
	var query: String = ""
	var query_pos: int = rest.find("?")
	if query_pos != -1:
		query = rest.substr(query_pos + 1)
		rest = rest.substr(0, query_pos)
	
	var host_end: int = rest.find("/")
	var host: String = rest.substr(0, host_end) if host_end != -1 else rest
	var path: String = rest.substr(host_end) if host_end != -1 else "/"
	var port: int = 443 if protocol == "https" else 80
	
	if ":" in host:
		var parts: PackedStringArray = host.split(":")
		host = parts[0]
		port = parts[1].to_int()
	
	# query 需拼回 path（HTTPClient 请求行应包含 query string）
	if not query.is_empty():
		path += "?" + query
	
	return {
		"protocol": protocol,
		"host": host,
		"port": port,
		"path": path
	}
