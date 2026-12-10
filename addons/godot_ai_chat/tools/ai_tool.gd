class_name GAC_AiTool
extends RefCounted

## 工具契约。
##
## 只描述工具本身：名称、描述、参数 Schema、执行入口。
## 路径管控、扩展名白名单、编辑器依赖等实现细节由适配层 GAC_EditorTool 提供。


# --- Public Vars ---

var tool_name: String = ""
var tool_description: String = ""


# --- Public Functions ---

## [必须重写] 返回工具参数的 JSON Schema (OpenAI 格式)
## 只需要返回 "parameters" 字段对应的内容
func get_parameters_schema() -> Dictionary:
	return {"type": "object", "properties": {}}


## [必须重写] 执行工具逻辑
## [param p_args]: AI 传入的参数字典
func execute(_p_args: Dictionary) -> GAC_ToolResult:
	return GAC_ToolResult.fail("Not implemented")


## [可覆写] 工具实例创建后注入运行时依赖（由工具目录适配器调用）。
func configure(_p_runtime: RefCounted) -> void:
	pass
