@tool
class_name GAC_AiSkill
extends Resource

## AI 技能定义资源
##
## 定义了一个“技能”，包含描述、系统指令文件以及相关的工具脚本。


# --- @export Vars ---

## 技能的唯一标识/名称 (例如 "Scene Builder")
@export var skill_name: String = ""

## 技能的简短描述 (用于 UI 显示或 Tooltip)
@export_multiline var description: String = ""

## 包含技能系统指令/指南的 Markdown 文件路径
## 该文件的内容将被注入到聊天上下文中。
@export_file("*.md", "*.txt") var instruction_file: String = ""

## 构成此技能的工具脚本路径列表
@export_file("*.gd") var tools: Array[String] = []

## 此技能的 Skill Agent 独立配置路径（可选，指向 .res 文件）
## 如果为空，则使用全局 GAC_SkillAgentConfig
## [为什么存路径而不内嵌资源] 配置里含 API Key，内嵌会把密钥抄进技能资源文件
@export_file("*.res") var skill_agent_config_path: String = ""


# --- Public Functions ---

## 加载本技能的 Skill Agent 配置
## [return]: 配置资源；路径为空或加载失败时返回 null（调用方回退到全局配置）
func get_agent_config() -> GAC_SkillAgentConfig:
	if skill_agent_config_path.is_empty() or not ResourceLoader.exists(skill_agent_config_path):
		return null
	
	return ResourceLoader.load(skill_agent_config_path, "", ResourceLoader.CacheMode.CACHE_MODE_IGNORE) as GAC_SkillAgentConfig
