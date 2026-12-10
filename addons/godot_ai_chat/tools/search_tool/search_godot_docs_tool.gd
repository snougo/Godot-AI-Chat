extends GAC_EditorTool

# 本地 Godot 离线文档搜索工具。
#
# 搜索 res://godot_doc 下的离线文档（路径固定，不开放参数）。
#   - 优先匹配文档标题（文件名），标题零命中的关键词才落到正文匹配。
#   - 只扫文档格式（md / txt），不扫脚本等格式 —— 项目源码请用 search_in_files。
#   - 只返回文档路径，不返回行号与内容：拿到路径后必须 read_file 才能判断内容是否相关。
#   - 离线文档缺失时直接返回转换指引，不做任何降级猜测。
#
# 所有降级路径（目录为空 / 正文扫描受限 / 结果数触顶）都会在输出首行
# 以 [PARTIAL] 标注，避免 AI 把"没扫到的范围"误判成"没有这个 API"。


# --- Constants ---

# 单个文件大小上限（超过此大小的文件跳过，防止大文件卡死）
const MAX_FILE_SIZE: int = 4096 * 4096

# 本地 Godot 离线文档根目录（固定路径）
const LOCAL_DOC_PATH: String = "res://godot_doc"

# 离线文档缺失时的统一提示
const MISSING_DOCS_MESSAGE: String = "Offline documentation not found. Please get the offline documentation processing scripts from `https://github.com/snougo/Godot-Doc-Conversion-Utils` and complete the offline documentation conversion."

# 参与搜索的扩展名：只扫文档格式，不扫脚本等格式
const DOC_EXTENSIONS: Array[String] = ["md"]

# 单个关键词最多展示的标题匹配条数
const MAX_TITLE_RESULTS_PER_KEYWORD: int = 20

# 文档正文扫描的文件数上限（标题零命中时才触发，防止 classes/ 上千文档全量扫描）
const DOC_CONTENT_MAX_FILES: int = 300

# 文档正文匹配的文件数上限（触顶时输出告警）
const DOC_CONTENT_MAX_RESULTS: int = 100


# --- Built-in Functions ---

func _init() -> void:
	tool_name = "search_godot_docs"
	tool_description = "Searches the local Godot offline documentation. titles first, document bodies as a fallback."


# --- Public Functions ---

func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"search": {
				"type": "string",
				"description": "Keywords, case-insensitive; separate several with spaces or commas (each reported separately)."
			}
		},
		"required": ["search"]
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var search: String = str(p_args.get("search", ""))
	if search.is_empty():
		return GAC_ToolResult.fail("Missing parameter: search")
	
	var keywords: PackedStringArray = _parse_keywords(search)
	if keywords.is_empty():
		return GAC_ToolResult.fail("Error: Keywords cannot be empty.")
	
	# 文档目录不存在或为空时无法降级，直接给出转换指引
	var doc_files: Array[String] = []
	_collect_doc_files(LOCAL_DOC_PATH, doc_files)
	doc_files.sort()
	if doc_files.is_empty():
		return GAC_ToolResult.fail(MISSING_DOCS_MESSAGE)
	
	var sections: PackedStringArray = PackedStringArray()
	var warns: PackedStringArray = PackedStringArray()
	var is_partial: bool = false
	var has_any_match: bool = false
	
	for kw in keywords:
		# 第一级：标题匹配。命中即止，不再为同一关键词扫正文（省掉几乎全部 IO，也避免正文噪音）
		var title_matches: Array[String] = _search_doc_titles(doc_files, kw)
		if not title_matches.is_empty():
			has_any_match = true
			sections.append(_format_title_matches(kw, title_matches))
			continue
		
		# 第二级：正文匹配。只收集命中文件的路径，不统计行号
		var content_result: Dictionary = _search_doc_contents(doc_files, kw)
		var content_paths: Array[String] = content_result["paths"]
		if not content_paths.is_empty():
			has_any_match = true
		
		if content_result["limited"]:
			is_partial = true
			warns.append("  [WARN] Body scan for `%s` covered only %d of %d documents (title-related ones first). Use a more specific keyword.\n" % [kw, content_result["scanned"], doc_files.size()])
		if content_result["hit_limit"]:
			is_partial = true
			warns.append("  [WARN] Body match limit reached (%d documents) for `%s`; more documents may match.\n" % [DOC_CONTENT_MAX_RESULTS, kw])
		
		sections.append(_format_content_matches(kw, content_paths))
	
	var parts: PackedStringArray = PackedStringArray()
	if is_partial:
		parts.append("[PARTIAL] Not every document was body-scanned — see the [WARN] lines below. A keyword listed as \"no match\" may still appear in an unscanned document.")
	
	parts.append("Godot docs: `%s` (%d documents)" % [LOCAL_DOC_PATH, doc_files.size()])
	if not warns.is_empty():
		parts.append("".join(warns).rstrip("\n"))
	
	parts.append("\n\n".join(sections))
	if has_any_match:
		parts.append("Use `read_file` on a matched path to read the content.")
	else:
		parts.append("No document matched. Titles are matched first, then document bodies. Try a shorter keyword, or use `search_web` / `fetch_web_content` for online docs.")
	
	return GAC_ToolResult.ok("\n\n".join(parts))


# --- Private Functions ---

# 读取文件并做统一预处理
# [return] {readable: bool, skipped: bool, binary: bool, content: String}
#   - skipped: 文件超过 MAX_FILE_SIZE
#   - binary:  内容含 null 字节，判定为非文本文件
# 注意：必须先按字节读取并检查 NUL，不能直接 get_as_text()。
# 后者会先做 UTF-8 校验，遇到 NUL 时调用引擎 ERR_PRINT 打印
# "Unicode parsing error ... Unexpected NUL character"，污染编辑器输出。
func _read_text_file(p_path: String) -> Dictionary:
	var result: Dictionary = {
		"readable": false,
		"skipped": false,
		"binary": false,
		"content": "",
	}
	
	var file: FileAccess = FileAccess.open(p_path, FileAccess.READ)
	if not is_instance_valid(file):
		return result
	
	var file_size: int = file.get_length()
	if file_size > MAX_FILE_SIZE:
		file.close()
		result["skipped"] = true
		return result
	
	var bytes: PackedByteArray = file.get_buffer(file_size)
	file.close()
	
	if bytes.find(0) != -1:
		result["binary"] = true
		return result
	
	result["readable"] = true
	# 统一换行符，保证行号统计与编辑器一致
	result["content"] = bytes.get_string_from_utf8().replace("\r\n", "\n").replace("\r", "\n")
	return result


# 解析关键词：支持数组或字符串（以空格/逗号分隔），并过滤空项
func _parse_keywords(p_keyword_input: Variant) -> PackedStringArray:
	var result: PackedStringArray = []
	
	if p_keyword_input is Array:
		for i in p_keyword_input:
			var item: String = str(i).strip_edges()
			if not item.is_empty():
				result.append(item)
	else:
		var parts: PackedStringArray = str(p_keyword_input).replace(",", " ").split(" ", false)
		for p in parts:
			var item: String = p.strip_edges()
			if not item.is_empty():
				result.append(item)
	
	return result


# 递归收集指定扩展名的文档文件（跳过隐藏文件/目录）
func _collect_doc_files(p_dir_path: String, p_result: Array[String]) -> void:
	var dir: DirAccess = DirAccess.open(p_dir_path)
	if dir == null:
		return
	
	dir.list_dir_begin()
	var file_name: String = dir.get_next()
	
	while not file_name.is_empty():
		# 跳过 "." / ".." 以及隐藏文件/目录
		if file_name.begins_with("."):
			file_name = dir.get_next()
			continue
		
		var full_path: String = p_dir_path.path_join(file_name)
		if dir.current_is_dir():
			_collect_doc_files(full_path, p_result)
		elif DOC_EXTENSIONS.has(file_name.get_extension().to_lower()):
			p_result.append(full_path)
		
		file_name = dir.get_next()
	
	dir.list_dir_end()


# 关键词归一化：仅转小写并去除首尾空白
func _normalize_keyword(p_keyword: String) -> String:
	return p_keyword.to_lower().strip_edges()


# 对文档列表做标题模糊匹配，返回按匹配优先级排序的路径
# 优先级：全等 > 前缀 > 包含 > 路径包含
# `Class.member` 回退：完整关键词无命中时，只用 `.` 前的类名再试一次
func _search_doc_titles(p_doc_files: Array[String], p_keyword: String) -> Array[String]:
	var keyword: String = _normalize_keyword(p_keyword)
	if keyword.is_empty():
		return []
	
	var matches: Array[String] = _match_titles(p_doc_files, keyword)
	
	if matches.is_empty() and "." in keyword:
		matches = _match_titles(p_doc_files, keyword.get_slice(".", 0).strip_edges())
	
	return matches


# 单次标题匹配，不做任何关键词截断/回退
func _match_titles(p_doc_files: Array[String], p_keyword: String) -> Array[String]:
	var keyword: String = p_keyword.to_lower().strip_edges()
	if keyword.is_empty():
		return []
	
	var keyword_compact: String = _strip_separators(keyword)
	
	var exact: Array[String] = []
	var prefix: Array[String] = []
	var contains: Array[String] = []
	var path_hit: Array[String] = []
	
	for doc_path in p_doc_files:
		var title: String = _extract_doc_title(doc_path)
		var title_compact: String = _strip_separators(title)
		
		if title == keyword or title_compact == keyword_compact:
			exact.append(doc_path)
		elif title.begins_with(keyword) or title_compact.begins_with(keyword_compact):
			prefix.append(doc_path)
		elif keyword in title or (keyword_compact.length() >= 3 and keyword_compact in title_compact):
			contains.append(doc_path)
		elif keyword in doc_path.to_lower():
			path_hit.append(doc_path)
	
	var result: Array[String] = []
	result.append_array(exact)
	result.append_array(prefix)
	result.append_array(contains)
	result.append_array(path_hit)
	return result


# 在文档正文中做大小写不敏感的子串匹配，只收集命中文件的路径（不统计行号）
# 标题与关键词相关的文档优先扫描：概念性提问的命中更容易集中在这类文档里
# [return] {paths: Array[String], scanned: int, limited: bool, hit_limit: bool}
func _search_doc_contents(p_doc_files: Array[String], p_keyword: String) -> Dictionary:
	var needle: String = _normalize_keyword(p_keyword)
	
	var paths: Array[String] = []
	var scanned: int = 0
	var hit_limit: bool = false
	
	if needle.is_empty():
		return {"paths": paths, "scanned": scanned, "limited": false, "hit_limit": hit_limit}
	
	var prioritized: Array[String] = []
	var rest: Array[String] = []
	for doc_path in p_doc_files:
		if needle in _extract_doc_title(doc_path):
			prioritized.append(doc_path)
		else:
			rest.append(doc_path)
	prioritized.append_array(rest)
	
	var limit: int = mini(prioritized.size(), DOC_CONTENT_MAX_FILES)
	for i in range(limit):
		if paths.size() >= DOC_CONTENT_MAX_RESULTS:
			hit_limit = true
			break
		
		var read_result: Dictionary = _read_text_file(prioritized[i])
		scanned += 1
		if not read_result["readable"]:
			continue
		if needle in String(read_result["content"]).to_lower():
			paths.append(prioritized[i])
	
	return {
		"paths": paths,
		"scanned": scanned,
		"limited": prioritized.size() > DOC_CONTENT_MAX_FILES,
		"hit_limit": hit_limit,
	}


# 提取文档标题：文件名去扩展名、转小写、去掉 `class_` 前缀
func _extract_doc_title(p_path: String) -> String:
	return p_path.get_file().get_basename().to_lower().trim_prefix("class_")


# 去除分隔符，用于忽略下划线/连字符/空格的差异（如 `input_event` 与 `inputevent`）
func _strip_separators(p_text: String) -> String:
	return p_text.replace("_", "").replace("-", "").replace(" ", "")


# 格式化标题匹配结果（只列路径）
func _format_title_matches(p_keyword: String, p_matches: Array[String]) -> String:
	var lines: PackedStringArray = PackedStringArray()
	lines.append("## `%s` — %d title match(es)" % [p_keyword, p_matches.size()])
	
	var limit: int = mini(p_matches.size(), MAX_TITLE_RESULTS_PER_KEYWORD)
	for i in range(limit):
		lines.append("- `%s`" % p_matches[i])
	if p_matches.size() > limit:
		lines.append("- ... (%d more)" % (p_matches.size() - limit))
	
	return "\n".join(lines)


# 格式化正文匹配结果（只列路径，不含行号与内容）
func _format_content_matches(p_keyword: String, p_paths: Array[String]) -> String:
	var lines: PackedStringArray = PackedStringArray()
	if p_paths.is_empty():
		lines.append("## `%s` — no title or body match" % p_keyword)
		return "\n".join(lines)
	
	lines.append("## `%s` — %d body match(es)" % [p_keyword, p_paths.size()])
	for doc_path in p_paths:
		lines.append("- `%s`" % doc_path)
	
	return "\n".join(lines)
