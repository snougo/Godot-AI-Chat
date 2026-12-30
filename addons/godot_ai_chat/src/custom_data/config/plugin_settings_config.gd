@tool
class_name GAC_PluginSettingsConfig
extends Resource

## 插件设置数据类
##
## 存储和管理插件的所有用户可配置项。


# --- @export Vars ---

## API 服务提供商类型
@export_enum("OpenAI-ChatCompletions", "OpenAI-Responses", "OpenCode Go", "ZhipuAI", "Google Gemini", "Anthropic-Compatible") var api_provider: String = "OpenAI-ChatCompletions"

## API 服务的基地址 (例如 "https://api.openai.com" 或本地模型的地址)
@export var api_base_url: String = ""
## API 密钥（可选，取决于服务提供商）
@export var api_key: String = ""
## 搜索引擎 Tavily 的密钥（可选）
@export var tavily_api_key: String = ""
## 网页阅读服务 Jina 的密钥（可选）
@export var jina_api_key: String = ""
## 每次请求中保留的最大对话轮数
@export_range(1, 50, 1) var max_chat_turns: int = 20
## 网络流式输出请求的超时时间（秒）
@export var network_timeout: int = 180
## AI 模型的"温度"参数，控制生成文本的随机性和创造性
@export_range(0.0, 2.0, 0.1) var temperature: float = 1.0

## 日志级别开关 (Bitmask: DEBUG=1, INFO=2, WARN=4, ERROR=8)
## 默认 14 (INFO|WARN|ERROR) = 2+4+8
@export_flags("Debug", "Info", "Warn", "Error") var log_flags: int = 14

## 当前工作区路径（用户手动设置，持久化到配置文件）
@export var workspace_path: String = "res://addons/godot_ai_chat"
## 系统提示词（System Prompt），用于设定 AI 的角色和行为准则
@export_multiline var system_prompt: String = ""

## 是否允许 AI 调用 run_editor_script 执行编辑器脚本。
## 默认关闭。Chat UI 中有快捷开关可控制。
@export var allow_editor_script_execution: bool = false
