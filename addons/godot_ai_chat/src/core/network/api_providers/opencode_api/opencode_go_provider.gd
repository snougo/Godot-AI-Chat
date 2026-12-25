class_name GAC_OpenCodeGoProvider
extends GAC_BaseLLMProvider

## OpenCode Go 服务提供商（数据驱动路由）
##
## 端点的协议族不再依赖硬编码的「模型 → 协议」数组，而由模型列表接口
## （{base}/v1/models）返回的元数据决定：
## - data[].api.<protocol>.base_url   该模型实际使用的端点基址（含族段与版本段）
## - data[].recommended_api           官方推荐的协议键
## - data[].type                      chat / decision / embedding，非 chat 不参与对话
##
## 协议键 → 族段（Base URL 之下第一段）由 PROTOCOL_FAMILY 描述；
## 版本段与端点名仍由各 Handler 自行补齐。本 Provider 只负责
## 「选哪个 Handler」+「拼哪个族段」，不改变任何 Handler 的请求格式。
##
## 路由解析顺序：
## 1. 运行时路由表（parse_model_list_response 填充，static 跨实例共享）
## 2. 默认 Chat Completions（无元数据时；并通过 GAC_Logger.warn 提示一次）
##
## [没有硬编码兜底] 既没有静态模型列表，也没有「模型 → 协议」猜测表：
## 无数据时的猜测既可能过期，又会掩盖「条目缺少 api 字段」这个真实异常。
##
## [为什么路由表是 static] GAC_ProviderFactory 每次操作都新建实例，
## 模型列表解析与随后的对话请求落在不同实例上，实例级路由表会丢失。
##
## [Base URL 语义] 配置里填的是 inference 根（默认 https://opencode.ai/inference/go），
## 不含族段与版本段。用户若多粘了族段/版本段，_normalize_base_url 会截回根。
##
## 官方文档:   https://opencode.ai/docs/console/go
## 官方 Base URL: https://opencode.ai/inference/go


# --- Constants ---

## 协议键 → 族段（Base URL 之下的第一段）
## 官方数据中出现的全部协议（含本插件尚未适配的 interactions / systemone / embeddings）
const PROTOCOL_FAMILY: Dictionary = {
	"chat-completions": "openai",
	"responses": "openai",
	"messages": "anthropic",
	"generate-content": "google",
	"interactions": "google",
	"systemone": "systemone",
	"embeddings": "openai",
}

## 本插件已适配的协议（按优先级）
## interactions 是 Gemini 的新协议，暂无 Handler；模型若同时声明 generate-content，
## _pick_protocol 会自动回退到后者，行为与 :generateContent 一致。
const SUPPORTED_PROTOCOLS: Array[String] = [
	"chat-completions",
	"responses",
	"messages",
	"generate-content",
]

## 无法判定协议时的默认值
const DEFAULT_PROTOCOL := "chat-completions"

## 免费模型在 OpenCode 之外的客户端一律 403（官方文档明示），
## 故默认从下拉框隐藏；如需调试可改为 false
const HIDE_FREE_TIER_MODELS := true

## Anthropic Messages API 版本头（opencode 兼容端点必需）
const ANTHROPIC_API_VERSION := "2023-06-01"

## 官方默认 Base URL：inference 根（不含族段与版本段）
const DEFAULT_BASE_URL := "https://opencode.ai/inference/go"

## 旧 Zen 端点特征串：官方已改为 /inference/go，命中即提示用户更换
const DEPRECATED_BASE_URL_MARKER := "/zen/"

## 客户端 User-Agent：opencode 要求客户端以自身身份标识，而非通用 SDK / HTTP 库名
## （版本号与 plugin.cfg 保持同步）
const USER_AGENT := "GodotAIChat/1.5.0 (Godot Editor Plugin)"

## opencode 会话路由头：同一对话的所有请求必须携带同一个稳定 ID
const SESSION_HEADER := "x-opencode-session"

## Base URL 中族段的识别集合（用于把误粘的族段截回 inference 根）
const FAMILY_SEGMENTS: Array[String] = ["openai", "anthropic", "google", "systemone"]


# --- Static Vars ---

## 运行时路由表：model_id -> {"protocol": String, "family": String}
## 跨实例共享（GAC_ProviderFactory 每次操作新建实例，见类注释）
static var _route_table: Dictionary = {}


# --- Private Vars ---

var _chat_handler: GAC_OpenAIChatCompletionsProvider
var _responses_handler: GAC_OpenAIResponsesProvider
var _anthropic_handler: GAC_AnthropicCompatibleProvider
var _google_handler: GAC_GeminiProvider

## 记录最近一次请求的模型名，供流式/非流式解析与能力查询时路由
var _last_model_name: String = ""

## 已提示过的未知模型集合（实例级去重）
## 注意：Provider 每次操作由 GAC_ProviderFactory 新建实例，故去重范围为
## “单次操作内，同一未知模型仅提示一次”；跨操作（新实例）会重新提示。
## 此为本意：既避免单次请求内重复刷屏，又保留对未知模型的持续可见提醒。
var _warned_unknown_models: Dictionary = {}


# --- Built-in Functions ---

func _init() -> void:
	_chat_handler = GAC_OpenAIChatCompletionsProvider.new()
	_responses_handler = GAC_OpenAIResponsesProvider.new()
	_anthropic_handler = GAC_AnthropicCompatibleProvider.new()
	
	# opencode 的 /anthropic/v1/messages 是官方协议透传，允许 tool_result 内联图片
	# 图片随 tool_result 正常透传，模型可正确解析画面
	_anthropic_handler.trust_inline_tool_images = true
	
	_google_handler = GAC_GeminiProvider.new()


# --- Public Functions ---

## 四种端点均为 SSE 协议
## （Google 组由请求参数 alt=sse 强制为 SSE，见 get_request_url）
func get_stream_parser_type() -> StreamParserType:
	return StreamParserType.SSE


## 重置四个 Handler 的流内状态
## 路由由 _last_model_name 决定，但为避免实例复用时的状态残留，四个 Handler 全部重置
func reset_stream_state() -> void:
	_chat_handler.reset_stream_state()
	_responses_handler.reset_stream_state()
	_anthropic_handler.reset_stream_state()
	_google_handler.reset_stream_state()


## [覆写] 告知本 Provider 当前使用的模型名
## 能力查询（工具 schema 方言 / inline 图片）发生在 build_request_body() 之前，
## 那时无法通过请求参数把模型名传进来，故由调用方（AIChatNetworkManager / Skill Agent）显式告知。
func set_active_model_name(p_model_name: String) -> void:
	_last_model_name = p_model_name


## [覆写] 提前接收 Base URL，并分发给内部 Handler
## Anthropic 兼容 Handler 需要它判定端点是否官方（方案 B 决定了是否内联工具图片）
func set_active_base_url(p_base_url: String) -> void:
	_anthropic_handler.set_active_base_url(_normalize_base_url(p_base_url))


## [覆写] 工具定义方言：仅 Google 原生端点需要 Gemini 顶展 schema
func requires_gemini_tool_schema() -> bool:
	return _route_of_name(_last_model_name).get("family", "") == "google"


## [覆写] 工具图片交付方式：直接委托当前协议 Handler 的能力声明
## Gemini inline_data / Responses function_call_output / 官方 Anthropic tool_result 支持内联；
## Chat Completions 的 tool 消息只接受文本；Anthropic 兼容网关按方案 B 默认不内联。
func supports_inline_tool_images() -> bool:
	return _handler_of_name(_last_model_name).supports_inline_tool_images()


## 获取 HTTP 请求头（按模型路由到对应协议的认证方式）
## opencode 的 .../anthropic/v1/messages 端点只接受 x-api-key 头，
## 不接受 Authorization: Bearer，否则返回 401 "Missing API key"
## opencode 服务端还要求客户端 (1) 使用自定义 User-Agent 自我标识，
## 每个对话携带稳定的 x-opencode-session，否则返回 400:
## "Request is missing x-opencode-session and cannot be routed efficiently."
func get_request_headers(p_api_key: String, p_stream: bool) -> PackedStringArray:
	var handler: GAC_BaseLLMProvider = _handler_of_name(_last_model_name)
	var headers: PackedStringArray = []
	
	if handler is GAC_AnthropicCompatibleProvider:
		headers.append("x-api-key: " + p_api_key)
		headers.append("anthropic-version: " + ANTHROPIC_API_VERSION)
		headers.append("Content-Type: application/json")
		if p_stream:
			headers.append("Accept: text/event-stream")
	else:
		# Chat / Responses 复用 OpenAI 侧的 Bearer；Google 组复用 GAC_GeminiProvider 的
		# 协议原生头（Content-Type + x-goog-api-key）
		headers = handler.get_request_headers(p_api_key, p_stream)
	
	# opencode 路由标识（模型列表 GET 请求同样经由本方法，需一并携带）
	headers.append("User-Agent: " + USER_AGENT)
	headers.append(SESSION_HEADER + ": " + _get_session_id())
	
	return headers


## 获取请求 URL（按模型路由到对应端点）
## Base URL 语义是 inference 根：族段由本方法按路由表补齐，
## 版本段与端点名由各 Handler 补齐（故绝不把完整 base_url 交给 Handler，否则拼出 /v1/v1/）。
## [p_model_name] 为空时返回模型列表端点 {base}/v1/models
func get_request_url(p_base_url: String, p_model_name: String, p_api_key: String, p_stream: bool) -> String:
	var root: String = _normalize_base_url(p_base_url)
	# [注意] 这里的赋值带一个「有意的副作用」：模型列表请求传入空模型名，会把当前模型名清空，
	# 从而让紧随其后的 get_request_headers() 落到 Chat 侧鉴权头 —— 这是必需的，
	# {base}/v1/models 需要 Bearer，而不是 Google 组协议原生的 x-goog-api-key。
	# 不要把本赋值挪到下方早退之后（那会让列表请求按「上一个模型」的路由取头）。
	_last_model_name = p_model_name
	# 模型列表请求：官方端点 {base}/v1/models
	# （Chat Handler 在「模型名为空」时正好拼出该地址）
	if p_model_name.is_empty():
		return _chat_handler.get_request_url(root, "", p_api_key, p_stream)
	
	# 统一剥离 provider / models 前缀后再路由与拼 URL：
	# 官方文档中 Go 模型在 OpenCode 配置里写作 opencode-go/<model-id>，
	# 动态模型列表也可能带上 models/ 前缀
	var model_id: String = _strip_provider_prefix(p_model_name)
	var route: Dictionary = _resolve_route(model_id)
	var family: String = str(route.get("family", PROTOCOL_FAMILY[DEFAULT_PROTOCOL]))
	var handler: GAC_BaseLLMProvider = _handler_of_route(route)
	var family_root: String = root.path_join(family)
	
	# Google 组：Gemini 原生流式默认返回 JSON 数组，与本 Provider 声明的 SSE 解析
	# （以及 Skill Agent 的 SSE 硬编码解析）不符，故补 ?alt=sse 强制 SSE 响应
	if handler is GAC_GeminiProvider:
		var google_url: String = handler.get_request_url(family_root, model_id, p_api_key, p_stream)
		if p_stream:
			google_url += "?alt=sse"
		return google_url
	
	return handler.get_request_url(family_root, model_id, p_api_key, p_stream)


## [子类覆写] 构建请求体（按模型路由到对应协议格式）
## 图片净化已由基类模板方法 build_request_body 统一完成
func build_request_body_impl(p_model_name: String, p_messages: Array[GAC_ChatMessage], p_temperature: float, p_stream: bool, p_tool_definitions: Array = []) -> Dictionary:
	var model_id: String = _strip_provider_prefix(p_model_name)
	_last_model_name = p_model_name
	return _handler_of_name(p_model_name).build_request_body(model_id, p_messages, p_temperature, p_stream, p_tool_definitions)


## 解析非流式响应（按模型路由，用于上下文压缩等场景）
## [加固] 解析阶段模型名为空 = 调用方漏掉了 set_active_model_name()，
## 此时会静默落到 Chat Completions 解析器，故打 warning 让遗漏可见。
func parse_non_stream_response(p_body_bytes: PackedByteArray) -> Dictionary:
	_warn_if_model_unknown()
	return _handler_of_name(_last_model_name).parse_non_stream_response(p_body_bytes)


## 解析单个流式数据块（按模型路由到对应协议的 SSE 事件解析）
func parse_stream_chunk(p_raw_chunk: Dictionary) -> GAC_LLMStreamDelta:
	_warn_if_model_unknown()
	return _handler_of_name(_last_model_name).parse_stream_chunk(p_raw_chunk)


## [启用] 官方提供 {base}/v1/models 端点，支持动态获取模型列表
func supports_model_list_api(_p_base_url: String) -> bool:
	return true


## 解析模型列表响应，并同步建立运行时路由表
## 兼容格式：
## 1) OpenAI 兼容： {"object":"list","data":[{"id":"...","api":{...}}, ...]}
## 2) 直接数组：   [{"id":"..."}, ...] 或 ["model-id", ...]
## 过滤规则：
## - type != "chat" 的模型（decision / embedding）不进入对话下拉，也不登记路由；
## - HIDE_FREE_TIER_MODELS 开启时隐藏 *-free 模型（非 OpenCode 客户端调用必 403）。
## [P1] 解析为空（格式不符/异常响应）时回退静态兜底列表。
## [注意] 仅覆盖"HTTP 200 但解析为空"；HTTP 非 200 仍由 AIChatNetworkManager 如实报错。
func parse_model_list_response(p_body_bytes: PackedByteArray) -> Array[String]:
	var json: Variant = JSON.parse_string(p_body_bytes.get_string_from_utf8())
	var list: Array[String] = []
	
	# 统一取出待遍历的条目数组
	var items: Array = []
	if json is Dictionary and json.get("data") is Array:
		items = json["data"]
	elif json is Array:
		items = json
	
	for raw_item: Variant in items:
		# 纯字符串条目：无协议元数据，按未知模型处理（路由时走兜底）
		if raw_item is String:
			list.append(raw_item)
			continue
		if not raw_item is Dictionary:
			continue
		
		var item: Dictionary = raw_item
		var model_id: String = str(item.get("id", ""))
		if model_id.is_empty():
			continue
		# 非对话模型（decision / embedding）不参与对话，也不该出现在下拉框
		if str(item.get("type", "chat")) != "chat":
			continue
		# 免费模型：非 OpenCode 客户端调用一律 403，默认隐藏
		if HIDE_FREE_TIER_MODELS and model_id.ends_with("-free"):
			continue
		
		_register_route(item)
		list.append(model_id)
	
	# 解析为空时不回退静态列表：交给 network_manager 走 failed 分支，
	# 让「列表获取失败」显式暴露，而不是给出可能过期的候选
	return list


## 静态兜底模型列表
## [为空是有意的] 模型清单以 /v1/models 为唯一来源；
## 列表获取失败时应显式报错，而不是回退到可能过期的硬编码清单。
func get_static_model_list() -> Array[String]:
	return []


# --- Private Functions ---

# 从模型列表条目登记路由（model_id -> {protocol, family}）
# [param p_item]: /v1/models 返回的单个模型条目
func _register_route(p_item: Dictionary) -> void:
	var model_id: String = str(p_item.get("id", ""))
	if model_id.is_empty():
		return
	
	var api: Variant = p_item.get("api", {})
	if not api is Dictionary or (api as Dictionary).is_empty():
		return
	var api_dict: Dictionary = api
	
	var protocol: String = _pick_protocol(p_item, api_dict)
	var entry: Variant = api_dict.get(protocol, {})
	var base_url: String = ""
	if entry is Dictionary:
		base_url = str((entry as Dictionary).get("base_url", ""))
	
	_route_table[model_id] = {
		"protocol": protocol,
		"family": _family_from_base_url(base_url, protocol),
	}


# 选择模型使用的协议：官方推荐优先，但只在本插件已适配的协议里挑
# 典型场景：gemini-4-argon 的 recommended_api 为 interactions（无 Handler），
# 但同一模型也声明了 generate-content，故回退到它，走 Gemini 原生 :generateContent
# [param p_item]: 模型条目（读取 recommended_api）
# [param p_api]: 模型条目的 api 对象（协议键的集合）
# [return]: 协议键
func _pick_protocol(p_item: Dictionary, p_api: Dictionary) -> String:
	var recommended: String = str(p_item.get("recommended_api", ""))
	if recommended in SUPPORTED_PROTOCOLS and p_api.has(recommended):
		return recommended
	
	for protocol: String in SUPPORTED_PROTOCOLS:
		if p_api.has(protocol):
			return protocol
	
	return DEFAULT_PROTOCOL


# 从官方 base_url 推导族段
# 例: "https://opencode.ai/inference/go/anthropic/v1" -> "anthropic"
# [重要] 只取路径后缀的第一段，不整段替换 base_url ——
# 否则用户在设置里填的代理地址会被静默绕过；版本段差异（v1 / v1beta）交给 Handler 处理。
# [param p_base_url]: 官方声明的模型端点基址
# [param p_protocol]: 协议键（base_url 不可解析时的兜底依据）
# [return]: 族段（"openai" / "anthropic" / "google" / "systemone"）
func _family_from_base_url(p_base_url: String, p_protocol: String) -> String:
	var marker := "/inference/go/"
	var idx: int = p_base_url.find(marker)
	
	if idx != -1:
		var rest: String = p_base_url.substr(idx + marker.length())
		var segment: String = rest.get_slice("/", 0)
		if segment in FAMILY_SEGMENTS:
			return segment
	
	# 非官方结构 / 网关裁剪过 / 缺少 api 字段：按协议键兜底
	return str(PROTOCOL_FAMILY.get(p_protocol, PROTOCOL_FAMILY[DEFAULT_PROTOCOL]))


# 解析模型的路由信息
# 顺序：运行时路由表 → 默认 Chat Completions（并提示一次）
# 不做任何协议猜测：没有元数据就明确走默认值，让异常可见
# [param p_model_id]: 已剥离前缀的模型 id
# [return]: {"protocol": String, "family": String}
func _resolve_route(p_model_id: String) -> Dictionary:
	if p_model_id.is_empty():
		return _default_route()
	
	var cached: Variant = _route_table.get(p_model_id, null)
	if cached is Dictionary:
		return cached
	
	# 路由表里没有该模型：条目缺少 api 字段，或列表尚未拉取。
	# 列表已拉取过（表非空）却仍查不到，说明是数据异常，提示一次。
	if not _route_table.is_empty():
		_warn_unknown_model(p_model_id)
	return _default_route()


# 默认路由（Chat Completions）
func _default_route() -> Dictionary:
	return {
		"protocol": DEFAULT_PROTOCOL,
		"family": str(PROTOCOL_FAMILY[DEFAULT_PROTOCOL]),
	}


# 按模型名取路由（内部先剥前缀）
func _route_of_name(p_model_name: String) -> Dictionary:
	return _resolve_route(_strip_provider_prefix(p_model_name))


# 按路由取协议 Handler
# [param p_route]: _resolve_route() 的返回值
# [return]: 对应的协议 Handler
func _handler_of_route(p_route: Dictionary) -> GAC_BaseLLMProvider:
	var protocol: String = str(p_route.get("protocol", DEFAULT_PROTOCOL))
	var family: String = str(p_route.get("family", PROTOCOL_FAMILY[DEFAULT_PROTOCOL]))
	
	match family:
		"google":
			return _google_handler
		"anthropic":
			return _anthropic_handler
		_:
			# openai 族：Responses 与 Chat Completions 共用同一族段，按协议区分
			return _responses_handler if protocol == "responses" else _chat_handler


# 按模型名取协议 Handler
# [param p_model_name]: 模型名（可带 provider / models 前缀；空串表示模型列表请求）
# [return]: 对应的协议 Handler
func _handler_of_name(p_model_name: String) -> GAC_BaseLLMProvider:
	if p_model_name.is_empty():
		# 模型列表请求与未知模型兜底都走 Chat 侧（列表接口需要 Bearer 头）
		return _chat_handler
	return _handler_of_route(_route_of_name(p_model_name))


# 未知模型提示（实例级去重，见 _warned_unknown_models 注释）
func _warn_unknown_model(p_model_id: String) -> void:
	if _warned_unknown_models.has(p_model_id):
		return
	_warned_unknown_models[p_model_id] = true
	
	GAC_Logger.warn("[OpenCodeGo]: Model '%s' has no routing metadata in the live /v1/models response (missing 'api' field) or is not listed there; routing to Chat Completions by default. If the request 404s, check the model's 'api' field at https://opencode.ai/inference/go/v1/models." % p_model_id)


# 解析阶段缺少模型名时提示（实例级去重，键用空串）
# [为什么不下沉到 _handler_of_name()] 模型列表请求会合法地传空模型名，
# 若在路由函数里检查，每次拉取列表都会误报。只有「解析响应」这一步的空名才是异常。
func _warn_if_model_unknown() -> void:
	if not _last_model_name.is_empty():
		return
	if _warned_unknown_models.has(""):
		return
	_warned_unknown_models[""] = true
	GAC_Logger.warn("[OpenCodeGo]: Response parsing called before set_active_model_name(); routing to the Chat Completions parser. The caller must call set_active_model_name(model) before building the request.")


# 剥离模型名上的 provider / models 前缀（用于端点路由与请求拼装）
# 例: "opencode-go/gemini-4-argon-contributor" -> "gemini-4-argon-contributor"
#     "models/gemini-4-argon-contributor"     -> "gemini-4-argon-contributor"
# [param p_model_name]: 原始模型名
# [return]: 剥前缀后的模型 id（无前缀时原样返回）
func _strip_provider_prefix(p_model_name: String) -> String:
	var model_id: String = p_model_name.strip_edges()
	var slash_idx: int = model_id.rfind("/")
	if slash_idx != -1:
		model_id = model_id.substr(slash_idx + 1)
	
	return model_id


# 规范化 Base URL：补全协议头、去除末尾斜杠、截回 inference 根、空值兜底
# Base URL 语义是「inference 根」，族段与版本段都不应出现在配置里；
# 若用户误粘 .../inference/go/anthropic/v1，会拼出 .../anthropic/v1/anthropic/v1/... 这类无效地址，
# 故此处先截族段、再剥版本段。
# [param p_base_url]: 用户配置的 Base URL
# [return]: 规范化后的 inference 根
func _normalize_base_url(p_base_url: String) -> String:
	var url: String = p_base_url.strip_edges()
	if url.is_empty():
		return DEFAULT_BASE_URL
	if url.find("://") == -1:
		url = "https://" + url
	
	while url.ends_with("/"):
		url = url.substr(0, url.length() - 1)
	
	# 误粘族段：.../inference/go/anthropic[/v1] → .../inference/go
	var marker := "/inference/go/"
	var marker_idx: int = url.find(marker)
	if marker_idx != -1:
		var segment: String = url.substr(marker_idx + marker.length()).get_slice("/", 0)
		if segment in FAMILY_SEGMENTS:
			url = url.substr(0, marker_idx + "/inference/go".length())
	
	# 误粘版本段：.../inference/go/v1 → .../inference/go
	if url.ends_with("/v1"):
		url = url.substr(0, url.length() - "/v1".length())
	elif url.ends_with("/v1beta"):
		url = url.substr(0, url.length() - "/v1beta".length())
	
	# 旧 Zen 端点已废弃，命中即提示（不做地址改写，避免掩盖配置错误）
	if url.contains(DEPRECATED_BASE_URL_MARKER):
		GAC_Logger.warn("[OpenCodeGo]: Base URL '%s' is the deprecated Zen endpoint. Set it to '%s' in the plugin settings." % [url, DEFAULT_BASE_URL])
	
	return url


# 获取当前生效的会话 ID（请求级覆盖 > 全局默认；两者皆空则懒生成，保证请求头永不为空）
func _get_session_id() -> String:
	var session_id: String = resolve_session_id()
	if session_id.is_empty():
		session_id = _generate_session_id()
		# 兜底生成的 ID 回写全局默认，让后续无请求级 ID 的调用（如模型列表）复用同一个稳定值
		set_conversation_session_id(session_id)
	
	GAC_Logger.debug("[OpenCodeGo] session=" + session_id)
	return session_id


# 生成 UUID v4 形态的随机会话 ID（opencode 只要求稳定且唯一，不限定格式）
static func _generate_session_id() -> String:
	var bytes: PackedByteArray = Crypto.new().generate_random_bytes(16)
	if bytes.size() != 16:
		# 极端异常兜底：保证返回非空 ID，避免再次触发 400
		return "godot-ai-chat-%d-%d" % [int(Time.get_unix_time_from_system()), randi()]
	
	# 按 RFC 4122 写入版本号 (4) 与变体位
	bytes[6] = (bytes[6] & 0x0F) | 0x40
	bytes[8] = (bytes[8] & 0x3F) | 0x80
	var hex: String = bytes.hex_encode()
	
	return "%s-%s-%s-%s-%s" % [
		hex.substr(0, 8),
		hex.substr(8, 4),
		hex.substr(12, 4),
		hex.substr(16, 4),
		hex.substr(20, 12),
	]
