class_name GAC_ZhipuAIProvider
extends GAC_OpenAIChatCompletionsProvider

## 智谱 AI (ZhipuAI) 的服务提供商实现
##
## 请求体/流式解析完全复用 Chat Completions 实现，仅覆盖 URL、模型列表与采样参数。
##
## [计费通道] 智谱存在两套互不相通、额度独立的通道，二者共用 paas/v4 协议栈：
## - 通用 API:     https://open.bigmodel.cn/api/paas/v4/chat/completions
## - Coding Plan:  https://open.bigmodel.cn/api/coding/paas/v4/chat/completions
## 用户填入哪个端点（或其别名）就使用哪套计费，URL 补全不会把两者互相改写。


# --- Constants ---

const URLHelper := preload("res://addons/godot_ai_chat/src/helper/url_helper.gd")

## 智谱AI支持的模型列表（官方模型编码，按能力从高到低排列）
const ZHIPUAI_MODELS: Array[String] = [
	"glm-5.4",
	"glm-5.3",
	"glm-5.3-flash",
]

## temperature 合法区间：智谱要求 [0.0, 1.0]（限两位小数），
## 而插件全局设置允许 0.0 ~ 2.0，越界会直接返回 400
const TEMPERATURE_MIN: float = 0.0
const TEMPERATURE_MAX: float = 1.0


# --- Private Vars ---

## 上一次解析出的计费通道（仅用于日志去重，避免每次请求刷屏）
var _last_billing_mode: String = ""


# --- Public Functions ---

## 智谱 V4 完美兼容 SSE
func get_stream_parser_type() -> StreamParserType:
	return StreamParserType.SSE


## 重写模型列表解析 - 直接返回硬编码的模型列表
func parse_model_list_response(_p_body_bytes: PackedByteArray) -> Array[String]:
	return ZHIPUAI_MODELS


## 智谱 V4 的 URL 规则：由 URLHelper 统一规范化，
## 同时兼容通用端点、Coding Plan 端点与海外 Z.AI 端点
func get_request_url(p_base_url: String, _p_model_name: String, _p_api_key: String, _p_stream: bool) -> String:
	return URLHelper.normalize_zhipu_url(p_base_url)


## 智谱 AI 不提供模型列表 API 端点，使用内置列表
func supports_model_list_api(_p_base_url: String) -> bool:
	return false


## 返回智谱 AI 内置模型列表
func get_static_model_list() -> Array[String]:
	return ZHIPUAI_MODELS


## 覆写请求体构建：修正 temperature 越界
##
## 智谱 temperature 合法区间为 [0.0, 1.0]，插件全局设置可到 2.0，越界会返回 400。
## 思考模式参数（thinking / reasoning_effort）不主动下发，交由服务端默认值控制：
## GLM-5 系列强制开启思考且默认 reasoning_effort=max，低版本模型收到未知参数反而可能报错。
func build_request_body_impl(p_model_name: String, p_messages: Array[GAC_ChatMessage], p_temperature: float, p_stream: bool, p_tool_definitions: Array = []) -> Dictionary:
	var body: Dictionary = super.build_request_body_impl(p_model_name, p_messages, p_temperature, p_stream, p_tool_definitions)
	
	var clamped_temperature: float = clampf(snappedf(p_temperature, 0.1), TEMPERATURE_MIN, TEMPERATURE_MAX)
	if not is_equal_approx(clamped_temperature, p_temperature):
		GAC_Logger.warn("[GAC_ZhipuAIProvider] temperature %.2f 超出智谱合法区间 [%.1f, %.1f]，已修正为 %.2f" % [p_temperature, TEMPERATURE_MIN, TEMPERATURE_MAX, clamped_temperature])
	body["temperature"] = clamped_temperature
	
	return body


## 记录 Base URL 所属的计费通道（通道变化时打印一次，便于排查额度扣在哪一侧）
func set_active_base_url(p_base_url: String) -> void:
	var mode: String = URLHelper.get_zhipu_billing_mode(p_base_url)
	if mode == _last_billing_mode:
		return
	_last_billing_mode = mode
	GAC_Logger.info("[GAC_ZhipuAIProvider] 当前计费通道: %s" % mode)
