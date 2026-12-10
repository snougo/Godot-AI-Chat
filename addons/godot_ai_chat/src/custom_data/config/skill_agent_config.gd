@tool
class_name GAC_SkillAgentConfig
extends Resource

## Skill Agent 独立配置文件


# --- @export Vars ---

@export_enum("OpenAI-ChatCompletions", "OpenAI-Responses", "Anthropic-Compatible", "OpenCode Go") var api_provider: String = "OpenAI-ChatCompletions"

@export var api_base_url: String = ""
@export var api_key: String = ""
@export var model_name: String = ""
@export var supports_vision: bool = false

@export_range(1, 200, 1) var max_chat_turns: int = 100
@export var network_timeout: int = 180
@export_range(0.0, 1.0, 0.1) var temperature: float = 1.0

@export_multiline var base_system_prompt: String = """##设定
你是一个技能专精的**Skill Agent**，用于执行特定目的的任务。

##职责
完成**Main Agent**分配的任务

## 核心原则
- 请严格遵守**SKILL INSTRUCTION**中的指令。
- 仔细阅读任务描述，理解你要做什么。
- 调用 `report_task_result` 工具进行任务报告，而不是直接回复。

> 如果工具调用一直失败，可按需跳过，切勿重复尝试。

---

"""


## 获取单例配置（如果不存在则自动创建）
static func get_config() -> GAC_SkillAgentConfig:
	var path: String = GAC_PluginPaths.SKILL_AGENT_CONFIG_PATH
	
	if ResourceLoader.exists(path):
		return ResourceLoader.load(path, "", ResourceLoader.CacheMode.CACHE_MODE_IGNORE)
	else:
		var config := GAC_SkillAgentConfig.new()
		ResourceSaver.save(config, path)
		GAC_ToolBox.update_editor_filesystem(path)
		return config
