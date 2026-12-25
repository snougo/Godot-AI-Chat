@tool
extends GAC_EditorTool

# Main Agent 用于创建 Skill Agent 的工具

const MODEL_CLIENT_SCRIPT := preload("res://addons/godot_ai_chat/src/core/network/network_manager.gd")


func _init() -> void:
	tool_name = "create_skill_agent"
	tool_description = "Creates a Skill Agent equipped with a specific Skill to accomplish a sub-task. It runs synchronously: you will block until it reports its final result."


func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"skill_name": {
				"type": "string",
				"description": "The exact name of the Skill to assign to the Skill Agent (case-sensitive)."
			},
			"task_description": {
				"type": "string",
				"description": "Detailed instructions on what you want the Skill Agent to do."
			}
		},
		"required": ["skill_name", "task_description"]
	}


func execute(args: Dictionary) -> GAC_ToolResult:
	var skill_name = args.get("skill_name", "")
	var task_desc = args.get("task_description", "")
	
	var skill_catalog: GAC_SkillCatalog = runtime.skill_catalog if runtime != null else null
	var available_names: Array[String] = []
	if skill_catalog != null:
		available_names = skill_catalog.get_skill_names()
	else:
		for raw_name: Variant in GAC_ToolRegistry.available_skills.keys():
			available_names.append(String(raw_name))
	
	if not available_names.has(skill_name):
		# 如果找不到，返回可用列表以引导 AI 纠正
		return GAC_ToolResult.fail("Error: Skill '%s' not found. Available skills are: [%s]" % [skill_name, ", ".join(available_names)])
	
	var skill_agent_orchestrator: GAC_SkillAgentOrchestrator = GAC_SkillAgentOrchestrator.new()
	skill_agent_orchestrator.name = "SkillAgentOrchestrator"
	skill_agent_orchestrator.skill_name = skill_name
	skill_agent_orchestrator.task_description = task_desc
	skill_agent_orchestrator.skill_catalog = skill_catalog
	skill_agent_orchestrator.tool_catalog = runtime.tool_catalog if runtime != null else null
	
	# Skill Agent 使用独立的模型客户端实例：避免它的流式增量进入主聊天窗口。
	var model_client: GAC_ModelClient = MODEL_CLIENT_SCRIPT.new()
	model_client.name = "SkillAgentModelClient"
	skill_agent_orchestrator.model_client = model_client
	skill_agent_orchestrator.add_child(model_client)
	
	var root: Window = Engine.get_main_loop().root # 找到编辑器的根节点
	root.add_child(skill_agent_orchestrator)
	
	# 阻塞等待 Skill Agent 任务循环结束
	var result_summary = await skill_agent_orchestrator.run_task()
	return GAC_ToolResult.ok(result_summary)
