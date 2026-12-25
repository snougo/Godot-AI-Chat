extends GAC_EditorTool

# 读取 Debugger Errors 标签页与 Stack Trace 标签页的 reason 横幅——运行时错误史，以及脚本解析错误的唯一落点。


const EditorConsoleReader := preload("res://addons/godot_ai_chat/src/helper/editor_console_reader.gd")


func _init() -> void:
	tool_name = "read_errors"
	tool_description = "Read game runtime error messages from Error Tab of Editor Debugger Panel. NOTE: s script parse error never reaches the Error Tab."


func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"limit": {
				"type": "integer",
				"description": "Newest error entries to return. Defaults to 10 with no cap."
			},
			"filter": {
				"type": "string",
				"description": "Optional case-insensitive substring; only entries whose text (time, message, or detail) contains it are returned."
			}
		},
		"required": []
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var limit: int = int(p_args.get("limit", 0))
	var filter: String = str(p_args.get("filter", ""))
	return GAC_ToolResult.ok(EditorConsoleReader.read_errors(limit, filter))
