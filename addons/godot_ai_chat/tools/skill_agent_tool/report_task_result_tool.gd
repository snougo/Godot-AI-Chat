@tool
extends GAC_EditorTool

# Skill Agent 专用的任务汇报工具
# 注意：这个工具不需要在 GAC_ToolRegistry 中注册，它是由 GAC_SkillAgentOrchestrator 动态加载的。


# --- Constants ---

# 工具名常量：GAC_SkillAgentOrchestrator 通过本常量识别汇报调用，避免工具定义与编排器两处字面量各自漂移
const TOOL_NAME: String = "report_task_result"


func _init() -> void:
	tool_name = TOOL_NAME
	tool_description = "Called when you have completed the task (whether it's success or failure)."


func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"status": {
				"type": "string",
				"enum": ["success", "failure"],
				"description": "task status."
			},
			"summary": {
				"type": "string",
				"description": "A detailed report of what you did, the final outcome, or the reason for failure."
			}
		},
		"required": ["status", "summary"]
	}


func execute(_args: Dictionary) -> GAC_ToolResult:
	# 这个工具的执行逻辑实际上会被 GAC_SkillAgentOrchestrator 拦截，这里只是占位
	return GAC_ToolResult.ok("Report Sent.")
