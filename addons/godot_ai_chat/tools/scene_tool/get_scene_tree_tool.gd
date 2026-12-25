@tool
extends GAC_BaseSceneTool

# 当前编辑场景的树结构。外部实例与挂载脚本会标出来，避免"往实例内部加节点"这类白干。


func _init() -> void:
	tool_name = "get_scene_tree"
	tool_description = "Gets scene tree hierarchy of the currently opened scene in Editor."


func get_parameters_schema() -> Dictionary:
	return {"type": "object", "properties": {}, "required": []}


func execute(_p_args: Dictionary) -> GAC_ToolResult:
	var root: Node = get_active_scene_root()
	if root == null:
		return GAC_ToolResult.fail("No active scene in the editor. Open one with `open_file` first.")
	
	var output: String = "%s\nroot: %s (%s)\n```\n%s\n```" % [
		scene_label(root),
		root.name,
		root.get_class(),
		get_scene_tree_string(root),
	]
	
	return GAC_ToolResult.ok(output)
