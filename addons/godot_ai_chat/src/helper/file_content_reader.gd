extends RefCounted

# 文件内容读取器
#
# 负责把磁盘上的文件转成可直接喂给模型的 Markdown 文本。
# 预算策略（不同文件类型相互独立）：
#
# 1. 脚本（gd / gdshader / glsl）：
#    - 未超 SCRIPT_FULL_BUDGET_CHARS → 返回完整源码；
#    - 超预算 → 返回骨架（签名 + 注释 + 行区间，函数体省略），可用 start_line / line_count 精读。
# 2. 场景（tscn / scn）：结构化摘要（场景树 + 资源清单 + 节点覆写 + 信号连接），不应用预算。
# 3. 资源（tres / res）：.tres 原文直出；.res 全属性（含默认值）；不应用预算。
# 4. 文本（md / json / cfg / txt / godot / uid / import）：应用 TEXT_FILE_BUDGET_CHARS，
#    在预算处从尾部截断（不省略中间、不保留尾部），并提示总行数 / 已读行数。
# 5. 图片元数据：只返回路径 / 尺寸 / 文件大小。


# --- Constants ---

const GDScriptTokenizer := preload("res://addons/godot_ai_chat/src/helper/gdscript_tokenizer.gd")

# 纯文本文件（md / json / cfg / txt / godot / uid / import）单次读取的字符预算
const TEXT_FILE_BUDGET_CHARS: int = 30000

# 代码文件（gd / gdshader / glsl）全量返回阈值：源码字符数 <= 此值 -> 原文全量；> 此值 -> 返回骨架
const SCRIPT_FULL_BUDGET_CHARS: int = 30000

# 骨架自身的降级阈值：骨架超长时先去注释行，仍超则兜底截断
const SCRIPT_OUTLINE_BUDGET_CHARS: int = 15000

# 骨架内单条声明折叠后最多展示的字符数（超出只保留首行）
const OUTLINE_DECL_MAX_CHARS: int = 200

# 函数体不超过该行数时，骨架直接内联完整源码（避免小函数还要回读）
const OUTLINE_INLINE_BODY_MAX_LINES: int = 3

# 小数组 / 字典 / Packed 数组的值原样展示的元素上限（超出只报类型与元素个数）
const SMALL_PACKED_PREVIEW_ITEMS: int = 8

# 需要按"只报元素个数"处理的 Packed 数组类型
const PACKED_ARRAY_TYPES: Array[int] = [
	TYPE_PACKED_BYTE_ARRAY,
	TYPE_PACKED_INT32_ARRAY,
	TYPE_PACKED_INT64_ARRAY,
	TYPE_PACKED_FLOAT32_ARRAY,
	TYPE_PACKED_FLOAT64_ARRAY,
	TYPE_PACKED_STRING_ARRAY,
	TYPE_PACKED_VECTOR2_ARRAY,
	TYPE_PACKED_VECTOR3_ARRAY,
	TYPE_PACKED_VECTOR4_ARRAY,
	TYPE_PACKED_COLOR_ARRAY,
]

# 内联子资源收集时跳过的无信息量元属性
const SKIPPED_INLINE_RESOURCE_PROPERTIES: Array[String] = [
	"resource_local_to_scene",
	"resource_path",
	"resource_name",
	"script",
]


# 读取脚本内容
# 不超预算：返回完整源码；超预算：返回骨架（outline）；
# 传了 start_line / line_count 的行窗口：按窗口原样返回
static func read_script_content(p_path: String, p_start_line: int = 1, p_line_count: int = 0) -> Dictionary:
	if not FileAccess.file_exists(p_path):
		return {"success": false, "data": "Error: File not found: " + p_path}
	
	var source_code: String = ""
	var ext: String = p_path.get_extension().to_lower()
	if ext in ["gd", "gdshader"]:
		# .gd / .gdshader 一律直读磁盘：编辑器环境下 load() 会命中 ResourceCache 的旧资源实例
		# （文件被外部改写后不会自动重载），source_code 是过期内容。
		# 读文件必须反映磁盘真相，否则写工具的"成功"永远无法被验证。
		var file: FileAccess = FileAccess.open(p_path, FileAccess.READ)
		if not is_instance_valid(file):
			return {"success": false, "data": "Error: Failed to open file: " + p_path}
		source_code = file.get_as_text()
		file.close()
		if source_code.is_empty():
			return {"success": false, "data": "Error: File is empty: " + p_path}
	else:
		var resource: Resource = load(p_path)
		if resource is Script:
			if not resource.has_source_code():
				return {"success": false, "data": "Error: Script has no source code: " + p_path}
			source_code = resource.source_code
		elif resource is Shader:
			source_code = resource.get_code()
		else:
			var file2: FileAccess = FileAccess.open(p_path, FileAccess.READ)
			if not is_instance_valid(file2):
				return {"success": false, "data": "Error: Failed to open file: " + p_path}
			source_code = file2.get_as_text()
			file2.close()
		if source_code.is_empty():
			return {"success": false, "data": "Error: File is empty: " + p_path}
	
	var lang_tag: String = "gdscript"
	match ext:
		"gdshader", "gdshaderinc": lang_tag = "gdshader"
		"glsl":                     lang_tag = "glsl"
	
	var header: String = "Content for Script: `%s`" % p_path.get_file()
	
	# 显式行窗口：按窗口切片原样返回（切片本身超预算时，在预算处截断并提示续读）
	var window: Dictionary = _apply_line_window(source_code, p_start_line, p_line_count)
	if window["windowed"]:
		var window_notices: Array[String] = []
		var total_lines: int = int(window["total"])
		var start_line: int = int(window["start"])
		window_notices.append("Lines %d-%d of %d requested (a deliberate window, not the whole file)." % [start_line, int(window["end"]), total_lines])
		var window_text: String = window["text"]
		var window_cut: Dictionary = _truncate_at_budget(window_text, SCRIPT_FULL_BUDGET_CHARS)
		if window_cut["truncated"]:
			window_notices.append(_format_tail_cut_notice(window_cut, start_line, total_lines))
			window_text = window_cut["text"]
		return {"success": true, "data": _build_output(header, window_text, lang_tag, "[PARTIAL]", window_notices)}
	
	# 未超预算：返回完整源码
	if source_code.length() <= SCRIPT_FULL_BUDGET_CHARS:
		return {"success": true, "data": _build_output(header, source_code, lang_tag)}
	
	# 超预算：返回骨架（签名 + 注释 + 行区间）
	var outline: Dictionary = _build_script_outline(p_path, source_code)
	var outline_text: String = outline["text"]
	var outline_notices: Array[String] = outline["notices"]
	if outline_text.length() > SCRIPT_OUTLINE_BUDGET_CHARS:
		outline_text = _degrade_outline(outline_text, SCRIPT_OUTLINE_BUDGET_CHARS)
		outline_notices.append("Outline was reduced to fit SCRIPT_OUTLINE_BUDGET_CHARS (%d chars)." % SCRIPT_OUTLINE_BUDGET_CHARS)
	
	return {"success": true, "data": _build_output(header, outline_text, lang_tag, "[OUTLINE]", outline_notices)}


#static func _add_line_numbers(p_source_code: String) -> String:
	#var lines: PackedStringArray = p_source_code.split("\n")
	#var line_number_width: int = max(3, str(lines.size()).length())
	#var result: String = ""
	#for i in range(lines.size()):
		#result += "%s | %s" % [str(i + 1).pad_zeros(line_number_width), lines[i]]
		#if i < lines.size() - 1:
			#result += "\n"
	#return result


# 读取资源文件内容
# .tres：纯文本原文直出，不应用预算（仍支持行窗口）
# .res：load() 后列出全部属性（含默认值，不做过滤），不应用预算
static func read_resource_content(p_path: String, p_start_line: int = 1, p_line_count: int = 0) -> Dictionary:
	if not FileAccess.file_exists(p_path):
		return {"success": false, "data": "Error: File not found: " + p_path}
	
	var ext: String = p_path.get_extension().to_lower()
	
	# .tres 是纯文本：原文直出，不应用文本预算
	if ext == "tres":
		return _read_text_impl(p_path, p_start_line, p_line_count, 0, "Content for Resource: `%s`" % p_path.get_file())
	
	# .res 是二进制：load() 后取全部属性（含默认值，不做过滤）
	var resource: Resource = load(p_path)
	if not resource:
		return {"success": false, "data": "Error: Failed to load resource: " + p_path}
	
	var parts: PackedStringArray = PackedStringArray()
	parts.append("- **Type**: %s" % resource.get_class())
	parts.append("- **Path**: `%s`" % p_path)
	if not resource.resource_name.is_empty():
		parts.append("- **Name**: %s" % resource.resource_name)
	
	var res_script: Variant = resource.get_script()
	if res_script is Script:
		var script_path: String = (res_script as Script).resource_path
		parts.append("- **Script**: `%s`" % (script_path if not script_path.is_empty() else "<built-in script>"))
	
	parts.append("")
	parts.append("**Properties (including defaults):**")
	for prop in resource.get_property_list():
		var usage: int = int(prop.usage)
		if usage & (PROPERTY_USAGE_GROUP | PROPERTY_USAGE_CATEGORY | PROPERTY_USAGE_SUBGROUP):
			continue
		if not (usage & (PROPERTY_USAGE_STORAGE | PROPERTY_USAGE_EDITOR | PROPERTY_USAGE_SCRIPT_VARIABLE)):
			continue
		var prop_name: String = str(prop.name)
		if prop_name == "script":
			continue
		parts.append("- **%s**: %s" % [prop_name, _format_scene_value(resource.get(prop_name), p_path, {})])
	
	var body: String = "\n".join(parts)
	
	return {"success": true, "data": _build_output("Content for Resource: `%s`" % p_path.get_file(), body, "")}


# 读取场景文件内容（结构摘要：场景树 + 资源清单 + 节点覆写 + 信号连接，不应用预算）
static func read_scene_content(p_path: String) -> Dictionary:
	if not FileAccess.file_exists(p_path):
		return {"success": false, "data": "Error: File not found: " + p_path}
	
	# 使用 CACHE_MODE_IGNORE 直读磁盘最新内容，避免命中旧缓存，同时不覆盖编辑器正在使用的缓存实例
	var resource: Resource = ResourceLoader.load(p_path, "PackedScene", ResourceLoader.CACHE_MODE_IGNORE)
	if not (resource is PackedScene):
		return {"success": false, "data": "Error: Failed to load scene as PackedScene: " + p_path}
	
	var packed_scene: PackedScene = resource as PackedScene
	var state: SceneState = packed_scene.get_state()
	if state == null:
		return {"success": false, "data": "Error: SceneState is null for: " + p_path}
	
	var summary_body: String = _build_scene_state_summary(p_path, state)
	
	return {"success": true, "data": _build_output("Content for Scene: `%s`" % p_path.get_file(), summary_body, "")}


# --- 文本文件读取 ---

# 读取纯文本文件内容（应用 TEXT_FILE_BUDGET_CHARS，撞预算处尾截断）
static func read_text_content(p_path: String, p_start_line: int = 1, p_line_count: int = 0) -> Dictionary:
	return _read_text_impl(p_path, p_start_line, p_line_count, TEXT_FILE_BUDGET_CHARS, "Content for File: `%s`" % p_path.get_file())


# 文本类读取实现（p_budget <= 0 表示不限制预算）
# [param p_header]: 首行标题
static func _read_text_impl(p_path: String, p_start_line: int, p_line_count: int, p_budget: int, p_header: String) -> Dictionary:
	if not FileAccess.file_exists(p_path):
		return {"success": false, "data": "Error: File not found: " + p_path}
	
	var file: FileAccess = FileAccess.open(p_path, FileAccess.READ)
	if not is_instance_valid(file):
		return {"success": false, "data": "Error: Failed to open file: " + p_path}
	var content: String = file.get_as_text()
	file.close()
	
	var extension: String = p_path.get_extension().to_lower()
	var window: Dictionary = _apply_line_window(content, p_start_line, p_line_count)
	var notices: Array[String] = []
	var text: String = window["text"]
	var total_lines: int = int(window["total"])
	var start_line: int = int(window["start"])
	if window["windowed"]:
		notices.append("Lines %d-%d of %d requested (a deliberate window, not the whole file)." % [start_line, int(window["end"]), total_lines])
	
	if p_budget > 0:
		var cut: Dictionary = _truncate_at_budget(text, p_budget)
		if cut["truncated"]:
			notices.append(_format_tail_cut_notice(cut, start_line, total_lines))
			text = cut["text"]
	
	var fence: String = ""
	if extension not in ["txt", "md"]:
		fence = extension
		if extension in ["godot", "import"]:
			fence = "ini"
	
	var tag: String = "[PARTIAL]" if not notices.is_empty() else ""
	
	return {"success": true, "data": _build_output(p_header, text, fence, tag, notices)}


# 图片元数据读取
static func read_image_metadata(p_path: String) -> Dictionary:
	if not FileAccess.file_exists(p_path):
		return {"success": false, "data": "Error: File not found: " + p_path}
	
	var supported_extensions: Array = ["png", "jpg", "jpeg", "svg"]
	var extension: String = p_path.get_extension().to_lower()
	if extension not in supported_extensions:
		return {"success": false, "data": "Error: Unsupported image format: " + extension}
	
	var texture: Texture2D = load(p_path)
	if not is_instance_valid(texture):
		return {"success": false, "data": "Error: Failed to load image: " + p_path}
	
	var file: FileAccess = FileAccess.open(p_path, FileAccess.READ)
	if not is_instance_valid(file):
		return {"success": false, "data": "Error: Failed to open image file: " + p_path}
	var file_size_bytes: int = file.get_length()
	file.close()
	
	var file_name: String = p_path.get_file()
	var md: String = "Context for Image: `%s`\n\n" % file_name
	md += "*   **Path**: `%s`\n" % p_path
	md += "*   **Dimensions**: %d x %d pixels\n" % [texture.get_width(), texture.get_height()]
	md += "*   **File Size**: %s\n" % _format_bytes(file_size_bytes)
	
	return {"success": true, "data": md}


#  --- 输出装配与压缩 ---

# 组装最终输出：首行标题（可选标记）+（可选）说明条目 + 正文（可选代码围栏）
# [param p_header]: 首行标题（如 "Content for File: `x.tres`"）
# [param p_body]: 正文
# [param p_fence]: 代码围栏语言标签，空字符串表示不加围栏
# [param p_tag]: 标题后的标记（"[PARTIAL]" / "[OUTLINE]"，空字符串表示不标记）
# [param p_notices]: 说明条目，仅在 p_tag 非空时输出
static func _build_output(p_header: String, p_body: String, p_fence: String, p_tag: String = "", p_notices: Array[String] = []) -> String:
	var chunks: PackedStringArray = PackedStringArray()
	chunks.append(p_header + ("  " + p_tag if not p_tag.is_empty() else ""))
	if not p_tag.is_empty():
		if p_tag == "[OUTLINE]":
			chunks.append("(Outline — function bodies are omitted; line numbers are 1-based file lines. Read any range with read_file(path, start_line=L, line_count=N), or one function with get_code_line_number(path, search=\"name\", mode=\"function\").)")
		else:
			chunks.append("(Partial content — read the notes below before drawing conclusions about this file. Structural lines are never altered; every abbreviation is counted in place.)")
		for notice in p_notices:
			chunks.append("- " + notice)
	
	if p_fence.is_empty():
		chunks.append("")
		chunks.append(p_body)
	else:
		chunks.append("```" + p_fence)
		chunks.append(p_body)
		chunks.append("```")
	
	return "\n".join(chunks)


# 按行裁剪正文（1-based，越界自动收敛）
# [param p_content]: 原始文本
# [param p_start_line]: 起始行
# [param p_line_count]: 读取行数（<= 0 表示读到末尾）
# [return]: {text: String, start: int, end: int, total: int, windowed: bool}
static func _apply_line_window(p_content: String, p_start_line: int, p_line_count: int) -> Dictionary:
	var lines: PackedStringArray = p_content.split("\n")
	var total: int = lines.size()
	var start: int = clampi(p_start_line, 1, maxi(total, 1))
	var end: int = total
	if p_line_count > 0:
		end = mini(start + p_line_count - 1, total)
	
	if start == 1 and end == total:
		return {"text": p_content, "start": 1, "end": total, "total": total, "windowed": false}
	
	return {
		"text": "\n".join(lines.slice(start - 1, end)),
		"start": start,
		"end": end,
		"total": total,
		"windowed": true,
	}


# 在预算处截断：只保留开头一段（不省略中间、不保留尾部）
# 优先在行边界处截断；首行本身超预算时按字符截断该行
# [param p_text]: 待截断文本（通常是从 p_start_line 开始的文本或行窗口切片）
# [param p_budget]: 字符预算（<= 0 表示不限制）
# [return]: {text, truncated, shown_lines, partial_line, kept_chars}
static func _truncate_at_budget(p_text: String, p_budget: int) -> Dictionary:
	var text_len: int = p_text.length()
	if p_budget <= 0 or text_len <= p_budget:
		return {"text": p_text, "truncated": false, "shown_lines": p_text.count("\n") + 1, "partial_line": false, "kept_chars": text_len}
	
	var nl: int = p_text.rfind("\n", p_budget)
	if nl <= 0:
		var head: String = p_text.substr(0, p_budget)
		return {"text": head, "truncated": true, "shown_lines": 1, "partial_line": true, "kept_chars": p_budget}
	
	var kept: String = p_text.substr(0, nl)
	
	return {"text": kept, "truncated": true, "shown_lines": kept.count("\n") + 1, "partial_line": false, "kept_chars": nl}


# 生成"撞预算被尾截断"的说明条目
# [param p_cut]: _truncate_at_budget() 的返回值
# [param p_start_line]: 被截断文本首行在文件中的行号（1-based）
# [param p_total_lines]: 文件总行数
static func _format_tail_cut_notice(p_cut: Dictionary, p_start_line: int, p_total_lines: int) -> String:
	var shown_lines: int = int(p_cut["shown_lines"])
	var last_shown: int = p_start_line + shown_lines - 1
	
	if p_cut["partial_line"]:
		return "Output budget reached in the middle of line %d (%d chars of that line shown); shown lines %d-%d of %d. Continue with read_file(path, start_line=%d, line_count=...)." % [last_shown, int(p_cut["kept_chars"]), p_start_line, last_shown, p_total_lines, last_shown]
	
	return "Output budget reached: shown lines %d-%d of %d; lines %d-%d were not included. Continue with read_file(path, start_line=%d, line_count=...)." % [p_start_line, last_shown, p_total_lines, last_shown + 1, p_total_lines, last_shown + 1]


#  --- 通用格式化 ---

static func _format_property_value(p_val: Variant) -> String:
	var type_id: int = typeof(p_val)
	
	# Packed 数组（网格顶点 / 索引缓冲等）只报类型与元素个数，绝不逐项展开
	if type_id in PACKED_ARRAY_TYPES:
		if p_val.size() <= SMALL_PACKED_PREVIEW_ITEMS:
			return str(p_val)
		return "[%s: %d items]" % [type_string(type_id), p_val.size()]
	
	match type_id:
		TYPE_STRING:
			return "\"%s\"" % p_val
		TYPE_INT, TYPE_FLOAT, TYPE_BOOL:
			return str(p_val)
		TYPE_ARRAY:
			return "[Array: %d items]" % p_val.size()
		TYPE_DICTIONARY:
			return "[Dictionary: %d keys]" % p_val.size()
		TYPE_OBJECT:
			if p_val is Resource:
				return "[Resource: %s]" % p_val.resource_path.get_file()
			return str(p_val)
		_:
			return str(p_val)


static func _format_bytes(p_bytes: int) -> String:
	if p_bytes < 1024:
		return "%d B" % p_bytes
	elif p_bytes < 1024 * 1024:
		return "%.2f KB" % (p_bytes / 1024.0)
	elif p_bytes < 1024 * 1024 * 1024:
		return "%.2f MB" % (p_bytes / (1024.0 * 1024.0))
	else:
		return "%.2f GB" % (p_bytes / (1024.0 * 1024.0 * 1024.0))


#  --- 场景摘要构建辅助函数 ---

# 将 SceneState 解析为 Markdown 结构化摘要（场景树 + 资源清单 + 节点覆写 + 信号连接）
static func _build_scene_state_summary(p_path: String, p_state: SceneState) -> String:
	var parts: PackedStringArray = PackedStringArray()
	var node_count: int = p_state.get_node_count()
	var conn_count: int = p_state.get_connection_count()
	
	parts.append("- **Path**: `%s`" % p_path)
	var base_state: SceneState = p_state.get_base_scene_state()
	if base_state != null and not base_state.get_path().is_empty():
		parts.append("- **Inherits**: `%s`" % base_state.get_path())
	parts.append("- **Nodes**: %d | **Connections**: %d" % [node_count, conn_count])
	
	# 收集内联子资源：Object instance_id -> {id: String, res: Resource}
	var inline_map: Dictionary = {}
	var inline_order: Array[Resource] = []
	# 收集磁盘上的外部资源：resource_path -> class
	var ext_map: Dictionary = {}
	for i in range(node_count):
		var prop_count: int = p_state.get_node_property_count(i)
		for p_idx in range(prop_count):
			var prop_name: String = str(p_state.get_node_property_name(i, p_idx))
			var prop_val: Variant = p_state.get_node_property_value(i, p_idx)
			_collect_inline_resources(prop_val, p_path, inline_map, inline_order)
			# script 已在 Hierarchy 中以 [script: ...] 标出，避免 On disk 清单重复
			if prop_name != "script":
				_collect_external_resources(prop_val, p_path, ext_map)
	
	# 1. 节点树概览 (Hierarchy)
	parts.append("")
	parts.append("### 1. Hierarchy")
	if node_count == 0:
		parts.append("*(empty scene)*")
	else:
		var tree_lines: PackedStringArray = PackedStringArray()
		# 记录已出现节点的视觉深度（路径 -> depth），解决 Editable Children 跨层级覆写时的跳级与重名问题
		var path_depth_map: Dictionary = {".": 0}
		
		for i in range(node_count):
			var raw_path: String = str(p_state.get_node_path(i))
			var clean_path: String = "." if (raw_path == "." or raw_path.is_empty()) else raw_path.lstrip("./")
			
			var depth: int = 0
			var display_name: String = str(p_state.get_node_name(i))
			
			if clean_path != ".":
				# 向上寻找最近一个已在 SceneState 中出现的祖先节点
				var ancestor_path: String = "."
				var rel_name: String = clean_path
				var slash_pos: int = clean_path.rfind("/")
				while slash_pos != -1:
					var candidate: String = clean_path.substr(0, slash_pos)
					if path_depth_map.has(candidate):
						ancestor_path = candidate
						rel_name = clean_path.substr(slash_pos + 1)
						break
					slash_pos = clean_path.rfind("/", slash_pos - 1)
				
				depth = int(path_depth_map.get(ancestor_path, 0)) + 1
				display_name = rel_name
				path_depth_map[clean_path] = depth
			
			var indent: String = "  ".repeat(depth)
			var node_type: String = str(p_state.get_node_type(i))
			var inst_scene: PackedScene = p_state.get_node_instance(i)
			var is_placeholder: bool = p_state.is_node_instance_placeholder(i)
			
			# 节点类别：PackedScene 实例 / 占位实例 / 继承节点 / 普通节点（节点类型）
			var kind_label: String = node_type
			if inst_scene != null and not inst_scene.resource_path.is_empty():
				kind_label = "PackedScene: %s" % inst_scene.resource_path
			elif is_placeholder:
				kind_label = "InstancePlaceholder: %s" % p_state.get_node_instance_placeholder(i)
			elif node_type.is_empty():
				kind_label = "InheritedNode"
			
			# 检查节点属性中的 unique_name_in_owner 与 script
			var is_unique: bool = false
			var script_label: String = ""
			var prop_count: int = p_state.get_node_property_count(i)
			for p_idx in range(prop_count):
				var p_name: String = str(p_state.get_node_property_name(i, p_idx))
				if p_name == "unique_name_in_owner":
					is_unique = bool(p_state.get_node_property_value(i, p_idx))
				elif p_name == "script":
					var s_val: Variant = p_state.get_node_property_value(i, p_idx)
					if s_val is Script:
						var s_res: Script = s_val as Script
						if _is_external_resource(s_res, p_path):
							script_label = s_res.resource_path
						else:
							var sid: int = s_res.get_instance_id()
							script_label = str(inline_map[sid]["id"]) if inline_map.has(sid) else "<built-in script>"
			
			var prefix: String = "%" if is_unique else ""
			var extra: String = ""
			if not script_label.is_empty():
				extra += " [script: %s]" % script_label
			var groups: PackedStringArray = p_state.get_node_groups(i)
			if not groups.is_empty():
				extra += " [groups: %s]" % ", ".join(groups)
			
			tree_lines.append("%s- %s%s (%s)%s" % [indent, prefix, display_name, kind_label, extra])
		
		parts.append("```")
		parts.append("\n".join(tree_lines))
		parts.append("```")
	
	# 2. 资源清单 (Resources)：只列类型与路径，不展开资源内部细节
	var has_inline_res: bool = not inline_order.is_empty()
	var has_ext_res: bool = not ext_map.is_empty()
	if has_inline_res or has_ext_res:
		parts.append("")
		parts.append("### 2. Resources")
		if has_inline_res:
			parts.append("**Inline:**")
			for res in inline_order:
				var entry: Dictionary = inline_map[res.get_instance_id()]
				var sub_id: String = str(entry["id"])
				var res_class: String = res.get_class()
				var res_name_suffix: String = (" \"%s\"" % res.resource_name) if not res.resource_name.is_empty() else ""
				parts.append("- **[%s]** `%s`%s" % [sub_id, res_class, res_name_suffix])
		if has_ext_res:
			parts.append("**On disk:**")
			var ext_paths: Array = ext_map.keys()
			ext_paths.sort()
			for rpath in ext_paths:
				parts.append("- `%s` (%s)" % [rpath, ext_map[rpath]])
	
	# 3. 节点覆写属性 (Node Overrides)
	parts.append("")
	parts.append("### 3. Node Overrides")
	var has_any_override: bool = false
	for i in range(node_count):
		var prop_lines: PackedStringArray = PackedStringArray()
		var prop_count: int = p_state.get_node_property_count(i)
		
		# 针对 Skeleton3D 的 bones/<idx>/<field> 海量姿态数据做折叠汇总
		var bone_indices: Dictionary = {}
		var bone_names: PackedStringArray = PackedStringArray()
		var bone_prop_total: int = 0
		
		for p_idx in range(prop_count):
			var p_name: String = str(p_state.get_node_property_name(i, p_idx))
			# script 与 unique_name_in_owner 已在 Hierarchy 树中直观标出，避免重复噪音
			if p_name in ["unique_name_in_owner", "script"]:
				continue
			
			if p_name.begins_with("bones/"):
				var slices: PackedStringArray = p_name.split("/")
				if slices.size() == 3 and slices[1].is_valid_int():
					bone_prop_total += 1
					var b_idx: int = slices[1].to_int()
					bone_indices[b_idx] = true
					if slices[2] == "name":
						bone_names.append("%d:%s" % [b_idx, str(p_state.get_node_property_value(i, p_idx))])
					continue
			
			var p_val: Variant = p_state.get_node_property_value(i, p_idx)
			prop_lines.append("  - `%s`: %s" % [p_name, _format_scene_value(p_val, p_path, inline_map)])
		
		if bone_prop_total > 0:
			var preview_limit: int = 12
			var bone_summary: String = ""
			if not bone_names.is_empty():
				var shown: PackedStringArray = bone_names.slice(0, preview_limit)
				bone_summary = ", ".join(shown)
				if bone_names.size() > preview_limit:
					bone_summary += ", … +%d more" % (bone_names.size() - preview_limit)
				prop_lines.append("  - `bones/*`: [%d bones (%d property entries elided): %s]" % [bone_indices.size(), bone_prop_total, bone_summary])
			else:
				prop_lines.append("  - `bones/*`: [%d bones overridden (%d property entries elided)]" % [bone_indices.size(), bone_prop_total])
		
		if not prop_lines.is_empty():
			has_any_override = true
			var raw_path: String = str(p_state.get_node_path(i))
			var display_path: String = "." if raw_path == "." else raw_path.lstrip("./")
			var node_type: String = str(p_state.get_node_type(i))
			if node_type.is_empty():
				if p_state.get_node_instance(i) != null:
					node_type = "PackedScene"
				elif p_state.is_node_instance_placeholder(i):
					node_type = "InstancePlaceholder"
				else:
					node_type = "InheritedNode"
			parts.append("- **`%s`** (%s):" % [display_path, node_type])
			parts.append("\n".join(prop_lines))
	
	if not has_any_override:
		parts.append("*(none)*")
	
	# 4. 信号连接 (Signal Connections)
	if conn_count > 0:
		parts.append("")
		parts.append("### 4. Signal Connections")
		for c_idx in range(conn_count):
			var src: String = str(p_state.get_connection_source(c_idx))
			var sig: String = str(p_state.get_connection_signal(c_idx))
			var dst: String = str(p_state.get_connection_target(c_idx))
			var method: String = str(p_state.get_connection_method(c_idx))
			if src != ".":
				src = src.lstrip("./")
			if dst != ".":
				dst = dst.lstrip("./")
			
			var line: String = "- `%s` --[%s]--> `%s` :: `%s()`" % [src, sig, dst, method]
			var extras: PackedStringArray = PackedStringArray()
			var binds: Array = p_state.get_connection_binds(c_idx)
			if not binds.is_empty():
				var bind_strs: PackedStringArray = PackedStringArray()
				for b in binds:
					bind_strs.append(_format_scene_value(b, p_path, inline_map))
				extras.append("binds=[%s]" % ", ".join(bind_strs))
			
			var unbinds: int = p_state.get_connection_unbinds(c_idx)
			if unbinds > 0:
				extras.append("unbinds=%d" % unbinds)
			
			var flags: int = p_state.get_connection_flags(c_idx)
			var flag_names: PackedStringArray = _format_connection_flags(flags)
			if not flag_names.is_empty():
				extras.append("flags=%s" % "|".join(flag_names))
			
			if not extras.is_empty():
				line += " (%s)" % ", ".join(extras)
			parts.append(line)
	
	return "\n".join(parts)


# 判断资源是否为独立的外部磁盘文件（排除内联及 ::SubResource 路径）
static func _is_external_resource(p_res: Resource, p_scene_path: String) -> bool:
	var rpath: String = p_res.resource_path
	
	if rpath.is_empty():
		return false
	if rpath.contains("::"):
		return false
	if rpath == p_scene_path:
		return false
	
	return true


# 递归收集属性中包含的内联子资源，按发现顺序编号为 SubResource_1, SubResource_2...
static func _collect_inline_resources(p_val: Variant, p_scene_path: String, p_map: Dictionary, p_order: Array[Resource]) -> void:
	var type_id: int = typeof(p_val)
	if type_id == TYPE_ARRAY:
		var arr: Array = p_val as Array
		for item in arr:
			_collect_inline_resources(item, p_scene_path, p_map, p_order)
		return
	elif type_id == TYPE_DICTIONARY:
		var dict: Dictionary = p_val as Dictionary
		for k in dict:
			_collect_inline_resources(k, p_scene_path, p_map, p_order)
			_collect_inline_resources(dict[k], p_scene_path, p_map, p_order)
		return
	
	if not (p_val is Resource):
		return
	
	var res: Resource = p_val as Resource
	if _is_external_resource(res, p_scene_path):
		return
	
	var obj_id: int = res.get_instance_id()
	if p_map.has(obj_id):
		return
	
	var sub_id: String = "SubResource_%d" % (p_order.size() + 1)
	p_map[obj_id] = {"id": sub_id, "res": res}
	p_order.append(res)
	
	# 递归扫描内联资源自身的属性（例如 Mesh 内部挂载的 Material、ShaderMaterial 内部的 Shader）
	for prop in res.get_property_list():
		var usage: int = int(prop.usage)
		if not (usage & (PROPERTY_USAGE_STORAGE | PROPERTY_USAGE_EDITOR | PROPERTY_USAGE_SCRIPT_VARIABLE)):
			continue
		var prop_name: String = str(prop.name)
		if prop_name in SKIPPED_INLINE_RESOURCE_PROPERTIES:
			continue
		_collect_inline_resources(res.get(prop_name), p_scene_path, p_map, p_order)


# 递归收集属性值中的外部（磁盘）资源：resource_path -> class
static func _collect_external_resources(p_val: Variant, p_scene_path: String, p_ext_map: Dictionary) -> void:
	var type_id: int = typeof(p_val)
	if type_id == TYPE_ARRAY:
		var arr: Array = p_val as Array
		for item in arr:
			_collect_external_resources(item, p_scene_path, p_ext_map)
		return
	elif type_id == TYPE_DICTIONARY:
		var dict: Dictionary = p_val as Dictionary
		for k in dict:
			_collect_external_resources(k, p_scene_path, p_ext_map)
			_collect_external_resources(dict[k], p_scene_path, p_ext_map)
		return
	
	if not (p_val is Resource):
		return
	var res: Resource = p_val as Resource
	if not _is_external_resource(res, p_scene_path):
		return
	var rpath: String = res.resource_path
	if not p_ext_map.has(rpath):
		p_ext_map[rpath] = res.get_class()


# 格式化场景中的属性值（将内联资源映射为 SubResource_N，外部资源显示完整路径）
static func _format_scene_value(p_val: Variant, p_scene_path: String, p_inline_map: Dictionary) -> String:
	var type_id: int = typeof(p_val)
	if type_id in PACKED_ARRAY_TYPES:
		return _format_property_value(p_val)
	
	match type_id:
		TYPE_OBJECT:
			if p_val == null:
				return "null"
			if p_val is Resource:
				var res: Resource = p_val as Resource
				if _is_external_resource(res, p_scene_path):
					return "[ExtResource: %s (%s)]" % [res.resource_path, res.get_class()]
				var obj_id: int = res.get_instance_id()
				if p_inline_map.has(obj_id):
					return "[%s: %s]" % [p_inline_map[obj_id]["id"], res.get_class()]
				return "[InlineResource: %s]" % res.get_class()
			return str(p_val)
		TYPE_ARRAY:
			var arr: Array = p_val as Array
			if arr.is_empty():
				return "[]"
			if arr.size() <= SMALL_PACKED_PREVIEW_ITEMS:
				var preview: PackedStringArray = PackedStringArray()
				for item in arr:
					preview.append(_format_scene_value(item, p_scene_path, p_inline_map))
				return "[%s]" % ", ".join(preview)
			return "[Array: %d items]" % arr.size()
		TYPE_DICTIONARY:
			var dict: Dictionary = p_val as Dictionary
			if dict.is_empty():
				return "{}"
			if dict.size() <= 4:
				var preview: PackedStringArray = PackedStringArray()
				for k in dict:
					preview.append("%s: %s" % [_format_scene_value(k, p_scene_path, p_inline_map), _format_scene_value(dict[k], p_scene_path, p_inline_map)])
				return "{%s}" % ", ".join(preview)
			return "[Dictionary: %d keys]" % dict.size()
		TYPE_NODE_PATH:
			return "NodePath(\"%s\")" % str(p_val)
		TYPE_STRING_NAME:
			return "&\"%s\"" % str(p_val)
		_:
			return _format_property_value(p_val)


# 解析信号连接的 ConnectFlags 枚举为可读标签（忽略默认的 CONNECT_PERSIST）
static func _format_connection_flags(p_flags: int) -> PackedStringArray:
	var names: PackedStringArray = PackedStringArray()
	
	if p_flags & Object.CONNECT_DEFERRED:
		names.append("DEFERRED")
	if p_flags & Object.CONNECT_ONE_SHOT:
		names.append("ONE_SHOT")
	if p_flags & Object.CONNECT_REFERENCE_COUNTED:
		names.append("REFERENCE_COUNTED")
	if p_flags & Object.CONNECT_APPEND_SOURCE_OBJECT:
		names.append("APPEND_SOURCE_OBJECT")
	
	return names


# --- 代码骨架生成 ---

# 构建代码骨架文本（GDScript / Shader）
# [return]: {text: String, notices: Array[String]}
static func _build_script_outline(p_path: String, p_source: String) -> Dictionary:
	var extension: String = p_path.get_extension().to_lower()
	var source: String = p_source.replace("\r\n", "\n").replace("\r", "\n")
	if extension in ["gdshader", "gdshaderinc", "glsl"]:
		return _build_shader_outline(source)
	
	var lines: PackedStringArray = source.split("\n")
	var total_lines: int = lines.size()
	var line_info: Dictionary = _compute_line_info(source)
	var out: PackedStringArray = PackedStringArray()
	_outline_scan_gdscript(lines, 0, total_lines, 0, line_info, out)
	
	var notices: Array[String] = []
	notices.append("File has %d lines; this outline omits function bodies. Read any range with read_file(path, start_line=L, line_count=N) using the `# Lx-Ly` annotations (line numbers are 1-based file lines)." % total_lines)
	
	return {"text": "\n".join(out), "notices": notices}


# 骨架超预算时的降级：去掉纯注释行（GDScript 的 #、Shader 的 // 与 /* */），仍超则兜底截断
static func _degrade_outline(p_text: String, p_budget: int) -> String:
	if p_text.length() <= p_budget:
		return p_text
	var lines: PackedStringArray = p_text.split("\n")
	var kept: PackedStringArray = PackedStringArray()
	for line in lines:
		var s: String = line.strip_edges()
		if s.begins_with("#") or s.begins_with("//") or s.begins_with("/*") or s.begins_with("*"):
			continue
		kept.append(line)
	var text: String = "\n".join(kept)
	if text.length() > p_budget:
		text = text.substr(0, p_budget) + "\n…(outline truncated)…"
		
	return text


# 计算 GDScript 每行结束时的括号累计深度，并标记多行字符串内部的行
# [return]: {depths: PackedInt32Array, string_rows: PackedByteArray}
static func _compute_line_info(p_source: String) -> Dictionary:
	var line_count: int = p_source.count("\n") + 1
	var depths: PackedInt32Array = PackedInt32Array()
	depths.resize(line_count)
	
	var string_rows: PackedByteArray = PackedByteArray()
	string_rows.resize(line_count)
	string_rows.fill(0)
	
	var tokens := GDScriptTokenizer.tokenize(p_source)
	for tk in tokens:
		var t: GDScriptTokenizer.Token = tk
		if t.type == GDScriptTokenizer.TokenType.OPERATOR:
			if t.value == "(" or t.value == "[" or t.value == "{":
				depths[t.line - 1] += 1
			elif t.value == ")" or t.value == "]" or t.value == "}":
				depths[t.line - 1] -= 1
		elif t.type == GDScriptTokenizer.TokenType.STRING:
			var span: int = t.value.count("\n")
			if span > 0:
				var row_from: int = t.line - 1
				var row_to: int = mini(row_from + span, line_count)
				for r in range(row_from, row_to):
					string_rows[r] = 1
	
	# 前缀和：depths[i] = 第 i 行结束时的累计深度
	var acc: int = 0
	for i in range(line_count):
		acc += depths[i]
		depths[i] = acc
	
	return {"depths": depths, "string_rows": string_rows}


# 扫描 GDScript 源码并输出骨架行（顶层与内嵌 class 递归）
# [param p_lines]: 源码行（0-based）
# [param p_from]: 扫描起点（0-based）
# [param p_to]: 扫描终点（0-based 独占）
# [param p_base_indent]: 当前层级成员的缩进量
# [param p_info]: _compute_line_info() 的返回值
# [param p_out]: 输出行收集器
static func _outline_scan_gdscript(p_lines: PackedStringArray, p_from: int, p_to: int, p_base_indent: int, p_info: Dictionary, p_out: PackedStringArray) -> void:
	var pending: PackedStringArray = PackedStringArray()
	var i: int = p_from
	
	while i < p_to:
		var raw: String = p_lines[i]
		var stripped: String = raw.strip_edges()
		
		if stripped.is_empty():
			_outline_push_blank(p_out)
			i += 1
			continue
		
		if stripped.begins_with("#"):
			p_out.append(raw)
			i += 1
			continue
		
		var indent: int = _outline_indent(raw)
		if indent > p_base_indent:
			# 正常情况下不会走到（块体已被整段跳过），保险起见跳过
			i += 1
			continue
		
		# 注解（@export / @onready / @rpc / @warning_ignore ...）挂到下一个声明上
		if stripped.begins_with("@"):
			pending.append(raw)
			i += 1
			continue
		
		# 函数
		if stripped.begins_with("func ") or stripped.begins_with("static func "):
			p_out.append_array(pending)
			pending.clear()
			i = _outline_emit_func(p_lines, i, p_to, p_info, p_out)
			continue
		
		# 内嵌 class
		if stripped.begins_with("class ") and stripped.ends_with(":"):
			p_out.append_array(pending)
			pending.clear()
			var class_end: int = _outline_find_block_end(p_lines, i + 1, p_to, indent, p_info)
			p_out.append(_outline_leading_ws(raw) + stripped + "  # L%d-%d (%d lines)" % [i + 1, class_end, class_end - i])
			var child_indent: int = _outline_first_indent(p_lines, i + 1, class_end, p_info)
			if child_indent > indent:
				_outline_scan_gdscript(p_lines, i + 1, class_end, child_indent, p_info, p_out)
			i = class_end
			continue
		
		# 声明（signal / enum / const / var）
		if stripped.begins_with("signal ") or stripped.begins_with("enum ") \
				or stripped.begins_with("const ") or stripped.begins_with("var ") \
				or stripped.begins_with("static var "):
			p_out.append_array(pending)
			pending.clear()
			i = _outline_emit_declaration(p_lines, i, p_to, p_info, p_out)
			continue
		
		# 其他顶层行（extends / class_name / 其他）：原样输出
		p_out.append_array(pending)
		pending.clear()
		p_out.append(raw)
		i += 1
	
	p_out.append_array(pending)


# 输出一个函数条目（小函数内联源码；大函数只保留签名 + 行区间），返回下一个待扫描行索引（0-based）
static func _outline_emit_func(p_lines: PackedStringArray, p_start: int, p_to: int, p_info: Dictionary, p_out: PackedStringArray) -> int:
	var indent: int = _outline_indent(p_lines[p_start])
	var sig_end: int = _outline_find_signature_end(p_lines, p_start, p_to, p_info)
	var body_end: int = _outline_find_block_end(p_lines, sig_end + 1, p_to, indent, p_info)
	
	var body_lines: int = body_end - (sig_end + 1)
	if body_lines <= OUTLINE_INLINE_BODY_MAX_LINES:
		for j in range(p_start, body_end):
			p_out.append(p_lines[j])
		return body_end
	
	var lead: String = _outline_leading_ws(p_lines[p_start])
	var sig: String = _outline_collapse_lines(p_lines, p_start, sig_end)
	p_out.append(lead + sig + "  # L%d-%d (%d lines)" % [p_start + 1, body_end, body_end - p_start])
	
	return body_end


# 输出一个声明条目（signal / enum / const / var），返回下一个待扫描行索引（0-based）
static func _outline_emit_declaration(p_lines: PackedStringArray, p_start: int, p_to: int, p_info: Dictionary, p_out: PackedStringArray) -> int:
	var stmt_end: int = _outline_find_statement_end(p_lines, p_start, p_to, p_info)
	var line_count: int = stmt_end - p_start + 1
	var lead: String = _outline_leading_ws(p_lines[p_start])
	
	if line_count == 1:
		var single: String = p_lines[p_start]
		if single.length() - lead.length() > OUTLINE_DECL_MAX_CHARS:
			p_out.append(lead + single.strip_edges().substr(0, OUTLINE_DECL_MAX_CHARS) + " …")
		else:
			p_out.append(single)
		return stmt_end + 1
	
	var collapsed: String = _outline_collapse_lines(p_lines, p_start, stmt_end)
	if collapsed.length() > OUTLINE_DECL_MAX_CHARS:
		collapsed = p_lines[p_start].strip_edges() + " …"
	
	p_out.append(lead + collapsed + "  # L%d-%d (%d lines)" % [p_start + 1, stmt_end + 1, line_count])
	
	return stmt_end + 1


# 查找函数签名结束行（括号平衡且以 ":" 结尾的行，0-based）
static func _outline_find_signature_end(p_lines: PackedStringArray, p_start: int, p_to: int, p_info: Dictionary) -> int:
	var depths: PackedInt32Array = p_info["depths"]
	var string_rows: PackedByteArray = p_info["string_rows"]
	var base: int = depths[p_start - 1] if p_start > 0 else 0
	
	for j in range(p_start, p_to):
		if string_rows[j] == 1:
			continue
		var s: String = _outline_strip_line_comment(p_lines[j]).strip_edges()
		if s.ends_with(":") and depths[j] <= base:
			return j
	
	return p_start


# 查找声明语句结束行（括号平衡且不以续行符结尾的行，0-based）
static func _outline_find_statement_end(p_lines: PackedStringArray, p_start: int, p_to: int, p_info: Dictionary) -> int:
	var depths: PackedInt32Array = p_info["depths"]
	var string_rows: PackedByteArray = p_info["string_rows"]
	var base: int = depths[p_start - 1] if p_start > 0 else 0
	
	for j in range(p_start, p_to):
		if string_rows[j] == 1:
			continue
		if depths[j] <= base:
			var s: String = _outline_strip_line_comment(p_lines[j]).strip_edges()
			if not s.ends_with("\\"):
				return j
	
	return p_to - 1


# 查找块（函数 / 内嵌 class）内容结束位置（0-based 独占索引；已裁掉块尾的空行 / 注释行）
static func _outline_find_block_end(p_lines: PackedStringArray, p_body_start: int, p_end: int, p_indent: int, p_info: Dictionary) -> int:
	var string_rows: PackedByteArray = p_info["string_rows"]
	var raw_end: int = p_end
	
	for j in range(p_body_start, p_end):
		if string_rows[j] == 1:
			continue
		var s: String = p_lines[j].strip_edges()
		if s.is_empty() or s.begins_with("#"):
			continue
		if _outline_indent(p_lines[j]) <= p_indent:
			raw_end = j
			break
	
	var last: int = raw_end - 1
	while last >= p_body_start:
		if string_rows[last] == 1:
			break
		var s2: String = p_lines[last].strip_edges()
		if s2.is_empty() or s2.begins_with("#"):
			last -= 1
			continue
		break
	
	return last + 1


# 取区间内第一个有效行（非空、非注释）的缩进；没有则返回 -1
static func _outline_first_indent(p_lines: PackedStringArray, p_from: int, p_to: int, p_info: Dictionary) -> int:
	var string_rows: PackedByteArray = p_info["string_rows"]
	
	for j in range(p_from, p_to):
		if string_rows[j] == 1:
			continue
		var s: String = p_lines[j].strip_edges()
		if s.is_empty() or s.begins_with("#"):
			continue
		return _outline_indent(p_lines[j])
	
	return -1


# 将多行文本折叠成单行（去掉每行首尾空白，用空格连接）
static func _outline_collapse_lines(p_lines: PackedStringArray, p_from: int, p_to: int) -> String:
	var parts: PackedStringArray = PackedStringArray()
	for j in range(p_from, p_to + 1):
		var s: String = p_lines[j].strip_edges()
		if s.is_empty():
			continue
		parts.append(s)
	
	return " ".join(parts)


# 行缩进量（制表符与空格均按 1 计）
static func _outline_indent(p_line: String) -> int:
	var count: int = 0
	
	for i in range(p_line.length()):
		var c: String = p_line[i]
		if c == " " or c == "\t":
			count += 1
		else:
			break
	
	return count


# 行首空白
static func _outline_leading_ws(p_line: String) -> String:
	var count: int = 0
	
	while count < p_line.length():
		var c: String = p_line[count]
		if c == " " or c == "\t":
			count += 1
		else:
			break
	
	return p_line.substr(0, count)


# 追加空行（连续空行只保留一个，且不在开头加）
static func _outline_push_blank(p_out: PackedStringArray) -> void:
	if p_out.is_empty():
		return
	if p_out[p_out.size() - 1] == "":
		return
	
	p_out.append("")


# 去除行尾注释（# 起；忽略字符串内的 #）
static func _outline_strip_line_comment(p_line: String) -> String:
	var quote: String = ""
	var i: int = 0
	var n: int = p_line.length()
	
	while i < n:
		var ch: String = p_line[i]
		if quote != "":
			if ch == "\\" and quote.length() == 1:
				i += 2
				continue
			if p_line.substr(i, quote.length()) == quote:
				i += quote.length()
				quote = ""
				continue
			i += 1
			continue
		if ch == "\"" or ch == "'":
			if p_line.substr(i, 3) == ch.repeat(3):
				quote = ch.repeat(3)
				i += 3
				continue
			quote = ch
			i += 1
			continue
		if ch == "#":
			return p_line.substr(0, i)
		i += 1
	
	return p_line


# 构建 Shader 骨架文本（gdshader / glsl）：顶层声明与块签名 + 行区间，跳过块体
# [return]: {text: String, notices: Array[String]}
static func _build_shader_outline(p_source: String) -> Dictionary:
	var lines: PackedStringArray = p_source.split("\n")
	var total_lines: int = lines.size()
	var depths: PackedInt32Array = _compute_shader_brace_depths(p_source)
	var out: PackedStringArray = PackedStringArray()
	var i: int = 0
	
	while i < total_lines:
		var raw: String = lines[i]
		var stripped: String = raw.strip_edges()
		if stripped.is_empty():
			_outline_push_blank(out)
			i += 1
			continue
		if stripped.begins_with("//") or stripped.begins_with("/*") or stripped.begins_with("*"):
			out.append(raw)
			i += 1
			continue
		var depth_before: int = depths[i - 1] if i > 0 else 0
		if depth_before > 0:
			# 块体内部（函数 / struct 等）：跳过
			i += 1
			continue
		if depths[i] > depth_before:
			# 顶层块：只保留签名 + 行区间
			var block_end: int = _outline_find_shader_block_end(depths, i + 1, total_lines)
			var header: String = stripped
			if header.length() > OUTLINE_DECL_MAX_CHARS:
				header = header.substr(0, OUTLINE_DECL_MAX_CHARS) + " …"
			out.append(_outline_leading_ws(raw) + header + "  # L%d-%d (%d lines)" % [i + 1, block_end, block_end - i])
			i = block_end
			continue
		# 顶层声明语句（uniform / varying / const / shader_type / render_mode / #define ...）
		out.append(raw)
		i += 1
	
	var notices: Array[String] = []
	notices.append("File has %d lines; this outline omits function and struct bodies. Read any range with read_file(path, start_line=L, line_count=N) using the `# Lx-Ly` annotations (line numbers are 1-based file lines)." % total_lines)
	
	return {"text": "\n".join(out), "notices": notices}


# 查找 Shader 顶层块的结束位置（深度回到 0 的行之后，0-based 独占索引）
static func _outline_find_shader_block_end(p_depths: PackedInt32Array, p_start: int, p_end: int) -> int:
	var j: int = p_start
	while j < p_end:
		if p_depths[j] <= 0:
			return j + 1
		j += 1
	
	return p_end


# 计算 Shader 每行结束时的花括号累计深度（忽略 //、/* */ 注释与字符串）
static func _compute_shader_brace_depths(p_source: String) -> PackedInt32Array:
	var line_count: int = p_source.count("\n") + 1
	var depths: PackedInt32Array = PackedInt32Array()
	depths.resize(line_count)
	
	var depth: int = 0
	var line_idx: int = 0
	var in_block_comment: bool = false
	var i: int = 0
	var total_len: int = p_source.length()
	
	while i < total_len:
		var ch: String = p_source[i]
		if ch == "\n":
			depths[line_idx] = depth
			line_idx += 1
			i += 1
			continue
		if in_block_comment:
			if ch == "*" and i + 1 < total_len and p_source[i + 1] == "/":
				in_block_comment = false
				i += 2
				continue
			i += 1
			continue
		if ch == "/" and i + 1 < total_len and p_source[i + 1] == "/":
			i += 2
			while i < total_len and p_source[i] != "\n":
				i += 1
			continue
		if ch == "/" and i + 1 < total_len and p_source[i + 1] == "*":
			in_block_comment = true
			i += 2
			continue
		if ch == "\"" or ch == "'":
			var quote: String = ch
			i += 1
			while i < total_len:
				var c2: String = p_source[i]
				if c2 == "\\":
					i += 2
					continue
				if c2 == "\n":
					depths[line_idx] = depth
					line_idx += 1
					i += 1
					continue
				i += 1
				if c2 == quote:
					break
			continue
		if ch == "{":
			depth += 1
		elif ch == "}":
			depth -= 1
		i += 1
	
	if line_idx < line_count:
		depths[line_idx] = depth
	
	return depths
