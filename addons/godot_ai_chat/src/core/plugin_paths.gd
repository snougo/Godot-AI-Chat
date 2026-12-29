class_name GAC_PluginPaths
extends RefCounted

## 插件路径常量类
##
## 集中管理插件中所有硬编码路径，便于维护和修改。


# --- Plugin Root ---

## 插件根目录
const PLUGIN_DIR: String = "res://addons/godot_ai_chat/"


# --- Configuration ---

## 插件配置文件夹
const CONFIGS_DIR: String = PLUGIN_DIR + "configs/"

## 插件配置资源文件路径
const SETTINGS_PATH: String = CONFIGS_DIR + "plugin_settings_config.res"

## Skill Agent 全局配置资源文件路径
const SKILL_AGENT_CONFIG_PATH: String = CONFIGS_DIR + "skill_agent_config.res"

## 上下文压缩配置资源文件路径
const COMPRESSION_CONFIG_PATH: String = CONFIGS_DIR + "context_compression_config.res"

## 写入管控配置资源文件路径
const READONLY_ZONE_CONFIG_PATH: String = CONFIGS_DIR + "readonly_zone_config.tres"

## 模型能力表资源文件路径
const MODEL_CAPABILITY_TABLE_PATH: String = CONFIGS_DIR + "model_capability_table.tres"

## Main Agent 工具配置资源文件路径
const MAIN_AGENT_TOOL_CONFIG_PATH: String = CONFIGS_DIR + "main_agent_tool_config.tres"


# --- Workspace ---

## 默认工作区路径
const DEFAULT_WORKSPACE: String = PLUGIN_DIR


# --- Tools ---

## 工具脚本根目录
const TOOL_DIR: String = PLUGIN_DIR + "tools/"


# --- Data Storage ---

## 聊天会话存档目录
const SESSION_DIR: String = PLUGIN_DIR + "chat_sessions/"

## 会话存档扩展名（二进制 .res：图片字节原样保存，体积小、加载快）
const SESSION_EXT: String = ".res"

## 编辑器脚本回滚备份目录（位于项目根目录，持久保存）
const BACKUP_DIR: String = "res://rollback_files/"


# --- Memory ---

## 记忆仓库资源文件路径
const MEMORY_STORE_PATH: String = PLUGIN_DIR + "memory_store.tres"


# --- Skills ---

## 技能目录
const SKILLS_DIR: String = PLUGIN_DIR + "skills/"

## 技能文件夹内的 Skill Agent 配置文件固定文件名（每技能一个）
const SKILL_CONFIG_FILE_NAME: String = "skill_agent_config.res"


# --- Theme ---

## 资源目录
const ASSETS_DIR: String = PLUGIN_DIR + "theme/"

## 代码高亮主题资源路径
const CODE_HIGHLIGHT_THEME: String = ASSETS_DIR + "code_hightlight.tres"


# --- Scenes ---

## 场景目录
const SCENE_DIR: String = PLUGIN_DIR + "scene/"

## AIChatHub场景路径
const CHAT_HUB_SCENE: String = SCENE_DIR + "chat_hub.tscn"

## 聊天消息块场景路径
const CHAT_MESSAGE_BLOCK_SCENE: String = SCENE_DIR + "chat_message_block.tscn"


# --- Public Functions ---

## 根据工作区路径生成 Todo List 文件路径
## @param workspace_path 工作区根目录 (如 "res://project/")
## @return Todo List 资源文件完整路径（例如："res://project/todo_list.tres"）
static func get_todo_list_path(workspace_path: String) -> String:
	var dir := workspace_path if workspace_path.ends_with("/") else workspace_path + "/"
	return dir + "todo_list.tres"
