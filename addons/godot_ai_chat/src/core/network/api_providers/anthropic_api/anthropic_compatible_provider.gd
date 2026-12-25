class_name GAC_AnthropicCompatibleProvider
extends GAC_BaseAnthropicProvider

## 通用 Anthropic 兼容服务提供商
##
## 用于连接支持 Anthropic /v1/messages 协议的第三方服务。
## 例如：OpenRouter, OneAPI, 或其他兼容网关。
## 特性：
## 1. 使用 Bearer Token 鉴权 (而非官方的 x-api-key)。
## 2. 自动修正 Base URL 路径。
## 警告：切勿在日志中打印 API Key


# --- Constants ---

const ANTHROPIC_API_VERSION := "2023-06-01"


# --- Public Vars ---

## 是否信任该网关对 tool_result 内联图片的透传（默认关闭）
## opencode 这类「官方协议透传」端点可由其 Provider 显式打开
var trust_inline_tool_images: bool = false


# --- Private Vars ---

# 当前会话的 Base URL：由 set_active_base_url() 提前注入，
# get_request_url() 每次调用也会刷新（双保险，不依赖调用顺序）
var _last_base_url: String = ""


# --- Public Functions ---

## 获取 HTTP 请求头
## 警告：p_api_key 包含敏感信息，切勿记录到日志
func get_request_headers(p_api_key: String, _p_stream: bool) -> PackedStringArray:
	var headers: PackedStringArray = []
	
	if _is_official_anthropic(_last_base_url):
		# 官方 Anthropic API：必须使用 x-api-key + anthropic-version，不认 Bearer
		headers.append("x-api-key: " + p_api_key)
		headers.append("anthropic-version: " + ANTHROPIC_API_VERSION)
	else:
		# 兼容网关 (如 OpenRouter, OneAPI) 使用标准 Bearer Token
		headers.append("Authorization: Bearer " + p_api_key)
		# 部分网关可能还需要 anthropic-version，加上比较保险
		#headers.append("anthropic-version: " + ANTHROPIC_API_VERSION)
	
	headers.append("Content-Type: application/json")
	return headers


## 获取请求的 URL
func get_request_url(p_base_url: String, p_model: String, _p_key: String, _p_stream: bool) -> String:
	_last_base_url = p_base_url
	# 如果 model 为空，通常意味着这是在请求模型列表 (AIChatNetworkManager.get_model_list)
	# 或者是某些特殊的检查。
	# 大多数兼容网关使用 /v1/models 来获取列表
	if p_model.is_empty():
		return _build_url(p_base_url, "models")
	
	return _build_url(p_base_url, "messages")


## 解析模型列表响应
## 兼容网关通常返回 OpenAI 格式的 { data: [{id: ...}] }
func parse_model_list_response(p_body_bytes: PackedByteArray) -> Array[String]:
	var json_str: String = p_body_bytes.get_string_from_utf8()
	var json: Variant = JSON.parse_string(json_str)
	var list: Array[String] = []
	
	if json == null:
		GAC_Logger.error("[AnthropicAPI]: Failed to parse model list JSON")
		return []
	
	if json is Dictionary and json.has("data") and json.data is Array:
		for raw_item: Variant in (json.data as Array):
			if raw_item is Dictionary and raw_item.has("id") and raw_item.id is String:
				list.append(String(raw_item.id))
	
	# 如果解析失败或列表为空，返回空数组（而非包含空字符串的数组）
	if list.is_empty():
		GAC_Logger.warn("[AnthropicAI]: No models found in response or empty data")
		return []
	
	return list


## DeepSeek 的 Anthropic 兼容端点不提供模型列表 API
func supports_model_list_api(p_base_url: String) -> bool:
	return p_base_url != "https://api.deepseek.com/anthropic"


## 返回 DeepSeek 内置模型列表
func get_static_model_list() -> Array[String]:
	return ["deepseek-v4-flash", "deepseek-v4-pro"]


## [覆写] 工具产出的图片是否内联到 tool_result
##
## 方案 B：只有官方 Anthropic 端点信任该结构；
## 兼容网关（DeepSeek / OpenRouter / OneAPI 等）回退为「图片转独立 User 消息」。
## 如需对某个网关放行，改为按 Base URL 精确判断即可。
func supports_inline_tool_images() -> bool:
	return SUPPORTS_INLINE_TOOL_IMAGES and (trust_inline_tool_images or _is_official_anthropic(_last_base_url))


## [覆写] 提前接收 Base URL
##
## supports_inline_tool_images() 需要 Base URL 判断端点是否官方，
## 而该查询发生在请求构造之前（get_request_url() 尚未调用），故由调用方提前注入。
func set_active_base_url(p_base_url: String) -> void:
	_last_base_url = p_base_url


# --- Private Functions ---

func _build_url(p_base: String, p_endpoint: String) -> String:
	var url: String = p_base.strip_edges()
	
	# 统一移除末尾斜杠
	while url.ends_with("/"):
		url = url.left(url.length() - 1)
	
	# 检查是否已包含完整路径
	var full_path: String = "/v1/" + p_endpoint
	if url.ends_with(full_path):
		return url  # 已经是完整路径，直接返回
	
	# 如果以 /v1 结尾，直接追加端点
	if url.ends_with("/v1"):
		return url + "/" + p_endpoint
	
	# 如果包含其他版本路径（如 /v2），警告但尊重用户输入
	if url.contains("/v"):
		GAC_Logger.warn("GAC_AnthropicCompatibleProvider: URL contains non-standard version path: " + url)
	
	# 标准拼接：添加 /v1/endpoint
	return url + "/v1/" + p_endpoint


# 判断是否为官方 Anthropic API（认证方式不同）
# 注意：企业代理/自定义域名若使用官方协议，需在此追加判断或改用手动配置
func _is_official_anthropic(p_base_url: String) -> bool:
	return p_base_url.contains("api.anthropic.com")
