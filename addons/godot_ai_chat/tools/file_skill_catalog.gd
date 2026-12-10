class_name GAC_FileSkillCatalog
extends GAC_SkillCatalog

## 基于 skills/ 目录的 GAC_AiSkill 资源目录适配器。


# --- Constants ---

const REPORT_TASK_TOOL_SCRIPT: Resource = preload("res://addons/godot_ai_chat/tools/skill_agent_tool/report_task_result_tool.gd")


# --- Public Vars ---

var runtime: GAC_ToolRuntimeContext = null


# --- Public Functions ---

func configure(p_runtime: GAC_ToolRuntimeContext) -> void:
	runtime = p_runtime


func get_skill(p_name: String) -> GAC_AiSkill:
	var resource: Variant = GAC_ToolRegistry.available_skills.get(p_name)
	if resource is GAC_AiSkill:
		return resource
	return null


func get_skill_names() -> Array[String]:
	return GAC_ToolRegistry.get_available_skill_names()


func get_instruction(p_name: String) -> String:
	var skill := get_skill(p_name)
	if skill == null or skill.instruction_file.is_empty():
		return ""
	if not FileAccess.file_exists(skill.instruction_file):
		return ""
	return FileAccess.get_file_as_string(skill.instruction_file)


func reload() -> void:
	GAC_ToolRegistry.reload_skills()


func create_tools(p_name: String) -> Dictionary:
	var result: Dictionary = {}
	if REPORT_TASK_TOOL_SCRIPT != null:
		var report_tool: GAC_AiTool = REPORT_TASK_TOOL_SCRIPT.new()
		result[report_tool.tool_name] = report_tool
	
	var skill := get_skill(p_name)
	if skill == null:
		return result
	for tool_path: String in skill.tools:
		if not FileAccess.file_exists(tool_path):
			continue
		var script: Resource = load(tool_path)
		if script is GDScript:
			var tool_instance: Object = script.new()
			if tool_instance is GAC_AiTool:
				if runtime != null:
					tool_instance.configure(runtime)
				result[tool_instance.tool_name] = tool_instance
	return result
