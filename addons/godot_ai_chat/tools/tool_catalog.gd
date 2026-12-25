class_name GAC_ToolCatalog
extends RefCounted

## 工具目录端口。
##
## 提供工具查找、工具定义和重新加载；具体实现负责从配置/文件系统加载工具。


# --- Public Functions ---

func get_tool(_p_name: String) -> GAC_AiTool:
	return null


func get_tools() -> Array[GAC_AiTool]:
	return []


func get_definitions(_p_for_gemini: bool = false) -> Array[Dictionary]:
	return []


func reload() -> void:
	pass
