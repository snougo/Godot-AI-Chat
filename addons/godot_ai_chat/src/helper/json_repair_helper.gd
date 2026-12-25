extends RefCounted

# JSON 修复工具
# 专门用于修复和清洗 LLM 输出的 JSON 数据的工具类。
# 能够处理 Markdown 包裹、未闭合的括号以及转义字符干扰。


# --- Public Functions ---

# 尝试从任意文本中提取并修复 JSON
# [return]: 修复后的 JSON 字符串。如果无法提取有效对象，返回 "{}"
static func repair_json(p_text: String) -> String:
	if p_text.is_empty():
		return "{}"
	
	# 1. 预处理：剥离 Markdown 代码块
	var clean_text: String = _strip_markdown(p_text)
	
	# 2. 尝试寻找最外层的 JSON 对象/数组边界
	# LLM 有时会在 JSON 前后说废话，我们需要找到第一个 { 或 [
	var start_idx: int = -1
	
	for i in range(clean_text.length()):
		var c: String = clean_text[i]
		if c == "{" or c == "[":
			start_idx = i
			break
	
	if start_idx == -1:
		return "{}" # 没找到 JSON 开始符
	
	# 从开始符截取后续内容
	var candidate: String = clean_text.substr(start_idx)
	
	# 3. 快速尝试：如果直接解析成功，就不折腾了
	if JSON.parse_string(candidate) != null:
		return candidate
	
	# 4. 基于栈的截断修复算法
	return _repair_truncated_json(candidate)


# --- Private Functions ---

# 剥离 ```json ... ``` 包裹
static func _strip_markdown(p_text: String) -> String:
	var result: String = p_text.strip_edges()
	
	if result.begins_with("```"):
		var newline_idx: int = result.find("\n")
		if newline_idx != -1:
			result = result.substr(newline_idx + 1)
		else:
			# 只有一行 ``` 的情况
			result = ""
		
		# 去除尾部的 ```
		result = result.strip_edges()
		if result.ends_with("```"):
			result = result.substr(0, result.length() - 3)
			
	return result.strip_edges()


# 核心算法：修复被截断的 JSON 字符串
static func _repair_truncated_json(p_json_str: String) -> String:
	var stack: Array[String] = []
	var in_string: bool = false
	var is_escaped: bool = false
	var result: String = p_json_str
	
	# 遍历字符串以维护栈状态
	for i in range(p_json_str.length()):
		var character: String = p_json_str[i]
		
		if is_escaped:
			is_escaped = false
			continue
		
		if character == "\\":
			is_escaped = true
			continue
		
		if character == "\"":
			in_string = not in_string
			continue
		
		if not in_string:
			if character == "{":
				stack.push_back("}")
			elif character == "[":
				stack.push_back("]")
			elif character == "}" or character == "]":
				if not stack.is_empty():
					var expected: String = stack.back()
					if character == expected:
						stack.pop_back()
					else:
						# 结构错乱（如 { ]），无法简单修复，放弃
						return "{}"
	
	# 遍历结束后的补全逻辑
	
	# 1. 如果还在字符串内，说明字符串被截断，先处理悬挂转义符再补全引号
	if in_string:
		if is_escaped and result.ends_with("\\"):
			result = result.left(-1)
		result += "\""
	
	# 2. 在闭合括号前，清理尾部的残缺关键字、悬挂冒号、悬挂逗号或无值 Key
	var in_object: bool = (not stack.is_empty() and stack.back() == "}")
	result = _sanitize_dangling_tail(result, in_object)
	
	# 3. 逆序补全所有未闭合的括号
	while not stack.is_empty():
		result += stack.pop_back()
	
	if JSON.parse_string(result) != null:
		return result
	
	return "{}"


# 清理闭合括号前的尾部残缺结构（残缺关键字/数字、悬挂冒号、悬挂逗号、对象内无冒号的残缺 Key）
static func _sanitize_dangling_tail(p_json: String, p_in_object: bool) -> String:
	var result: String = _fix_truncated_keywords(p_json).strip_edges()
	
	# 若在对象内且末尾是一个完整字符串，检查它是否是尚未写出 ":" 的残缺 Key
	if p_in_object and result.ends_with("\""):
		result = _remove_dangling_object_key(result).strip_edges()
	
	# 末尾是悬挂逗号（如 {"a": 1, 或 [1, ）→ 剥离逗号
	while result.ends_with(","):
		result = result.left(-1).strip_edges()
	
	# 末尾是悬挂冒号（如 {"a": 1, "b": ）→ 补 null
	if result.ends_with(":"):
		result += " null"
	
	return result


# 若对象末尾的字符串前导分隔符是 '{' 或 ','（而非 ':'），说明它是无值的残缺 Key，将其剥离
static func _remove_dangling_object_key(p_json: String) -> String:
	var in_str: bool = false
	var is_esc: bool = false
	var last_quote_start: int = -1
	
	for i in range(p_json.length()):
		var c: String = p_json[i]
		if is_esc:
			is_esc = false
			continue
		if c == "\\":
			is_esc = true
			continue
		if c == "\"":
			if not in_str:
				in_str = true
				last_quote_start = i
			else:
				in_str = false
	
	if last_quote_start <= 0:
		return p_json
	
	# 向前跳过空白，查看该字符串前的结构字符
	var prev_idx: int = last_quote_start - 1
	while prev_idx >= 0 and p_json[prev_idx] in " \t\n\r":
		prev_idx -= 1
	
	if prev_idx < 0:
		return p_json
	
	var prev_char: String = p_json[prev_idx]
	if prev_char == ",":
		# 形如 {"a": 1, "b" → 剥离 ", \"b\""
		return p_json.substr(0, prev_idx)
	elif prev_char == "{":
		# 形如 {"b" → 剥离 "\"b\""，保留 "{"
		return p_json.substr(0, prev_idx + 1)
	
	return p_json


# 修复被截断的 JSON 关键字或数字字面量（如 "nu" → "null", "tru" → "true", "12." → "12.0" 等）
static func _fix_truncated_keywords(p_json: String) -> String:
	const TRUNCATED_MAP: Dictionary = {
		"n": "null", "nu": "null", "nul": "null",
		"t": "true", "tr": "true", "tru": "true",
		"f": "false", "fa": "false", "fal": "false", "fals": "false",
		"-": "0"
	}
	
	# 快速路径：已经是合法 JSON，无需修复
	if JSON.parse_string(p_json) != null:
		return p_json
	
	# 从末尾跳过空白和闭合括号，定位到最后一个值的末尾
	var end: int = p_json.length() - 1
	while end >= 0 and p_json[end] in " \t\n\r}]":
		end -= 1
	if end < 0:
		return p_json
	
	# 检查该位置是否在字符串引号内（在引号内的内容不处理）
	var in_str: bool = false
	var is_esc: bool = false
	for i in range(end + 1):
		if is_esc:
			is_esc = false
			continue
		var c: String = p_json[i]
		if c == "\\":
			is_esc = true
		elif c == "\"":
			in_str = not in_str
	
	if in_str:
		return p_json  # 在引号内，不应修改
	
	# 从 end 向前找到分隔符，提取潜在残缺值
	var start: int = end
	while start >= 0 and p_json[start] not in ":{,[":
		start -= 1
	
	var candidate: String = p_json.substr(start + 1, end - start).strip_edges()
	if TRUNCATED_MAP.has(candidate):
		return p_json.left(start + 1) + TRUNCATED_MAP[candidate] + p_json.right(end + 1)
	
	# 残缺浮点数/科学计数法尾部（如 "12."、"1e"、"1e-"、"1E+"）补 "0"
	if not candidate.is_empty():
		var tail_char: String = candidate[candidate.length() - 1]
		if tail_char in ".eE+-":
			var patched: String = candidate + "0"
			if patched.is_valid_float():
				return p_json.left(start + 1) + patched + p_json.right(end + 1)
	
	return p_json
