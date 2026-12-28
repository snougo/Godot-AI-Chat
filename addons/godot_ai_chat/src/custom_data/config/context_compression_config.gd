@tool
class_name GAC_ContextCompressionConfig
extends Resource

## 上下文压缩配置
##
## 用于配置上下文压缩功能使用的 LLM 模型参数。
## 当对话轮次超过 max_chat_turns 时，会自动触发压缩：
## 保留第一轮原始对话，将其余轮次送 LLM 进行摘要，
## 然后在新会话中拼接 [第一轮] + [摘要] 继续对话。


# --- @export Vars ---

## 是否启用上下文压缩（关闭时自动触发路径回退为截断逻辑，手动压缩按钮也会被禁用）
@export var enabled: bool = false

## 摘要请求使用的 API 服务提供商类型
@export_enum("OpenAI-ChatCompletions", "OpenAI-Responses", "Anthropic-Compatible", "OpenCode Go") var api_provider: String = "OpenAI-ChatCompletions"

## API 服务的基地址。（必填，需以 http:// 或 https:// 开头；不再回退到主对话配置）
@export var api_base_url: String = ""

## API 密钥。（远程服务必填；本地/内网推理服务可留空）
@export var api_key: String = ""

## 摘要模型名称（建议使用快速、廉价的模型）
@export var model_name: String = ""

## 摘要请求的温度参数（建议较低温度以获得稳定输出）
@export_range(0.0, 2.0, 0.1) var temperature: float = 1.0

## 摘要请求的系统提示词
@export_multiline var summary_prompt: String = """你的任务是把下面这段对话整理成一份「交接式总结」。它会作为一条用户消息插入新会话中，读者是新会话中接手的 AI 助手，因此该总结应当可以让对方能无歧义地接着干，不需要用户重新解释背景。

严格按以下标题输出，顺序、名称均不得增删改；某项为空时写「无」：

## 任务背景
## 已完成的工作
## 关键决策
## 当前状态
## 待办事项
## 重要约束
## 已排除的方案
## 关键文件

要求：
- 只用对话中已确认的事实，禁止推测和补全；信息不足处标注「待确认」。
- 用「文件路径 + 符号名」指代代码，不要粘贴源码。
- 忽略寒暄与重复的工具记录。
- 被推翻的方案是重要的过程决策信息，其格式为「尝试了什么 → 为何放弃」；只保留结论与原因，不要复述过程或工具输出。
- 若输入中已包含上一份总结，在它基础上更新，不要写成对总结的再总结。
- 语言与对话的主要语言一致。
- 不要开场白或结语，直接从第一个标题开始。
"""


# --- Public Functions ---

## 校验配置是否完整、格式是否合法
## [return] 空字符串表示有效；否则返回问题描述
func validate() -> String:
	var problems: PackedStringArray = []
	
	if api_provider.strip_edges().is_empty():
		problems.append("api_provider is empty")
	
	var url: String = api_base_url.strip_edges()
	if url.is_empty():
		problems.append("api_base_url is empty")
	elif not (url.begins_with("http://") or url.begins_with("https://")):
		problems.append("api_base_url is invalid (must start with http:// or https://)")
	elif _extract_host(url).is_empty():
		problems.append("api_base_url has no parsable host")
	
	if model_name.strip_edges().is_empty():
		problems.append("model_name is empty")
	
	# 本地/内网推理服务通常不做鉴权，仅远程服务才强制要求 api_key
	if not url.is_empty() and not is_local_service(url) and api_key.strip_edges().is_empty():
		problems.append("api_key is empty (required for remote services)")
	
	if problems.is_empty():
		return ""
	return "Configuration problems: " + "; ".join(problems)


## 获取配置资源（如果不存在则自动创建一份默认配置）
## [desc] 与其他配置类（readonly_zone / skill_agent / main_agent_tool / model_capability）保持一致：
##        每次调用都直接从磁盘加载，改完 .tres 立即生效，无需重启或重载插件
## [return] 配置资源；文件存在但加载失败时返回 null（调用方按「配置错误」处理）
static func get_config() -> GAC_ContextCompressionConfig:
	var path: String = GAC_PluginPaths.COMPRESSION_CONFIG_PATH
	
	if ResourceLoader.exists(path):
		return ResourceLoader.load(path, "", ResourceLoader.CacheMode.CACHE_MODE_IGNORE) as GAC_ContextCompressionConfig
	
	# 文件不存在：生成一份全默认配置作为模板（默认字段为空，校验会失败并弹窗提示）
	var config := GAC_ContextCompressionConfig.new()
	ResourceSaver.save(config, path)
	GAC_ToolBox.update_editor_filesystem(path)
	return config


## 判断 API 基地址是否指向本地/内网推理服务
## [desc] Ollama / LM Studio / llama.cpp / vLLM 等本地部署服务一般无效验，无需 api_key
static func is_local_service(p_base_url: String) -> bool:
	var host: String = _extract_host(p_base_url)
	if host.is_empty():
		return false
	
	# 回环地址
	if host == "localhost" or host == "::1" or host == "0.0.0.0":
		return true
	if host.begins_with("127."):
		return true
	
	# 私有网段（局域网内的自建推理服务）
	if host.begins_with("10.") or host.begins_with("192.168."):
		return true
	if host.begins_with("172."):
		var parts: PackedStringArray = host.split(".")
		if parts.size() >= 2 and parts[1].is_valid_int():
			var second: int = int(parts[1])
			if second >= 16 and second <= 31:
				return true
	
	return false


# --- Private Functions ---

# 从 URL 中提取主机名（剥离协议、路径、认证段、端口）
static func _extract_host(p_base_url: String) -> String:
	var s: String = p_base_url.strip_edges().to_lower()
	
	var scheme_idx: int = s.find("://")
	if scheme_idx != -1:
		s = s.substr(scheme_idx + 3)
	
	var path_idx: int = s.find("/")
	if path_idx != -1:
		s = s.substr(0, path_idx)
	
	var at_idx: int = s.rfind("@")
	if at_idx != -1:
		s = s.substr(at_idx + 1)
	
	# 带方括号的 IPv6（如 [::1]:11434）
	if s.begins_with("["):
		var close_idx: int = s.find("]")
		if close_idx != -1:
			return s.substr(1, close_idx - 1)
		return s
	
	# 裸 IPv6 无法区分端口，原样返回
	if s.count(":") > 1:
		return s
	
	var port_idx: int = s.rfind(":")
	if port_idx != -1:
		s = s.substr(0, port_idx)
	
	return s
