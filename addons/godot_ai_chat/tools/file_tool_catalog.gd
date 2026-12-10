class_name GAC_FileToolCatalog
extends GAC_ToolCatalog

## 基于 MainAgentToolConfig 与工具脚本文件的工具目录适配器。


# --- Public Functions ---

func get_tool(p_name: String) -> GAC_AiTool:
	return GAC_ToolRegistry.get_tool(p_name)


func get_tools() -> Array[GAC_AiTool]:
	var result: Array[GAC_AiTool] = []
	for raw_tool: Variant in GAC_ToolRegistry.main_agent_tools.values():
		if raw_tool is GAC_AiTool:
			result.append(raw_tool)
	return result


func get_definitions(p_for_gemini: bool = false) -> Array[Dictionary]:
	return GAC_ToolRegistry.get_all_tool_definitions(p_for_gemini)


func reload() -> void:
	GAC_ToolRegistry.reload_core_tools_only()
