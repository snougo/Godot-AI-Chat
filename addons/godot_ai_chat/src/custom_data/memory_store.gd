@tool
class_name GAC_MemoryStore
extends Resource

## 记忆仓库
## 管理所有记忆条目的存储、检索、召回。


# --- Constants ---

## 类型排序权重（数值越小越靠前）
const TYPE_ORDER: Dictionary = {
	"lesson_learned": 0,
	"design_rationale": 1,
	"user_preference": 2
}


# --- @export Vars ---

@export var entries: Array[GAC_MemoryEntry] = []


# --- Public Functions ---

func get_next_id() -> int:
	if entries.is_empty():
		return 1
	var max_id: int = 0
	for item in entries:
		if item.id > max_id:
			max_id = item.id
	return max_id + 1


## 添加记忆条目
func add_entry(p_title: String, p_content: String, p_type: String, p_scope: String = "workspace", p_workspace_path: String = "", p_session_source: String = "", p_topic: String = "") -> GAC_MemoryEntry:
	if not GAC_MemoryEntry.is_valid_type(p_type):
		GAC_Logger.error("Invalid memory type: %s" % p_type)
		return null
	if not GAC_MemoryEntry.is_valid_scope(p_scope):
		GAC_Logger.error("Invalid scope: %s" % p_scope)
		return null
	
	var entry := GAC_MemoryEntry.new()
	entry.id = get_next_id()
	entry.title = p_title
	entry.content = p_content
	entry.scope = p_scope
	entry.memory_type = p_type
	entry.topic = p_topic
	entry.workspace_path = p_workspace_path
	entry.session_source = p_session_source
	
	entries.append(entry)
	return entry


## 更新记忆条目
func update_entry(p_id: int, p_updates: Dictionary) -> bool:
	for entry in entries:
		if entry.id == p_id:
			if p_updates.has("title"): entry.title = p_updates.title
			if p_updates.has("content"): entry.content = p_updates.content
			if p_updates.has("memory_type") and GAC_MemoryEntry.is_valid_type(p_updates.memory_type):
				entry.memory_type = p_updates.memory_type
			if p_updates.has("topic"): entry.topic = p_updates.topic
			if p_updates.has("workspace_path"): entry.workspace_path = p_updates.workspace_path
			return true
	return false


## 删除记忆条目
func delete_entry(p_id: int) -> bool:
	for i in range(entries.size()):
		if entries[i].id == p_id:
			entries.remove_at(i)
			return true
	return false


# --- 检索 ---

## 按工作区+话题检索
func search(p_workspace_path: String = "", p_topic: String = "", p_limit: int = 10) -> Array[GAC_MemoryEntry]:
	var results: Array[GAC_MemoryEntry] = []
	
	for entry in entries:
		# 工作区过滤
		if not p_workspace_path.is_empty():
			if _normalize_path(entry.workspace_path) != _normalize_path(p_workspace_path):
				continue
		
		# 话题过滤
		if not p_topic.is_empty() and entry.topic != p_topic:
			continue
		
		results.append(entry)
	
	# 按类型 → 创建时间排序
	results.sort_custom(_compare_entries)
	
	if results.size() > p_limit:
		results = results.slice(0, p_limit)
	
	for entry in results:
		entry.access_count += 1
		entry.last_accessed = Time.get_datetime_string_from_system()
	
	return results


## 根据工作区召回相关记忆（用于 ContextBuilder 自动注入）
func get_relevant(p_workspace_path: String, p_limit: int = 5) -> Array[GAC_MemoryEntry]:
	if p_workspace_path.is_empty():
		return []
	
	var global_results: Array[GAC_MemoryEntry] = []
	var workspace_results: Array[GAC_MemoryEntry] = []
	
	for entry in entries:
		if entry.scope == "global":
			global_results.append(entry)
		elif _normalize_path(entry.workspace_path) == _normalize_path(p_workspace_path):
			workspace_results.append(entry)
	
	# 工作区记忆：排序 + 截断（受 limit 限制）
	workspace_results.sort_custom(_compare_entries)
	if workspace_results.size() > p_limit:
		workspace_results = workspace_results.slice(0, p_limit)
	
	# 全局记忆：排序但不截断
	global_results.sort_custom(_compare_entries)
	
	# 合并：全局在前，工作区在后
	var results: Array[GAC_MemoryEntry] = global_results + workspace_results
	
	# 更新访问信息
	for entry in results:
		entry.access_count += 1
		entry.last_accessed = Time.get_datetime_string_from_system()
	
	return results


## 获取统计信息
func get_statistics() -> Dictionary:
	var stats: Dictionary = {}
	for mtype in GAC_MemoryEntry.get_valid_types():
		stats[mtype] = {"count": 0}
	
	for entry in entries:
		if stats.has(entry.memory_type):
			stats[entry.memory_type].count += 1
	
	return stats


## 获取指定工作区所有已存在的话题及对应记忆数量（字典：话题名 → 条数）
func get_topics(p_workspace_path: String = "") -> Dictionary:
	var topic_counts: Dictionary = {}
	for entry in entries:
		if not p_workspace_path.is_empty():
			if _normalize_path(entry.workspace_path) != _normalize_path(p_workspace_path):
				continue
		if not entry.topic.is_empty():
			if not topic_counts.has(entry.topic):
				topic_counts[entry.topic] = 0
			topic_counts[entry.topic] += 1
	# 按键名排序
	var sorted: Dictionary = {}
	var keys: Array[String] = []
	for key in topic_counts.keys():
		keys.append(key)
	keys.sort()
	for key in keys:
		sorted[key] = topic_counts[key]
	return sorted


# --- 持久化 ---

## 加载记忆仓库；文件不存在时自动创建并保存
static func load_or_create() -> GAC_MemoryStore:
	if ResourceLoader.exists(GAC_PluginPaths.MEMORY_STORE_PATH):
		return load(GAC_PluginPaths.MEMORY_STORE_PATH) as GAC_MemoryStore
	
	var store := GAC_MemoryStore.new()
	store.save()
	return store


## 保存记忆仓库
func save() -> Error:
	return ResourceSaver.save(self, GAC_PluginPaths.MEMORY_STORE_PATH)


# --- 内部方法 ---

# 路径归一化：去除尾部斜杠，确保路径比较一致性
static func _normalize_path(p_path: String) -> String:
	return p_path.trim_suffix("/").trim_suffix("\\")


func _compare_entries(a: GAC_MemoryEntry, b: GAC_MemoryEntry) -> bool:
	# 1 按类型排序
	var a_order: int = TYPE_ORDER.get(a.memory_type, 99)
	var b_order: int = TYPE_ORDER.get(b.memory_type, 99)
	if a_order != b_order:
		return a_order < b_order
	
	# 2 按时间降序
	return a.created_at > b.created_at


# 词级模糊匹配：查询词中的任意一个词出现在文本中即匹配
#func _fuzzy_match(p_query: String, p_text: String) -> bool:
	# 按空格分词（适用于英文）
	#var words: PackedStringArray = p_query.split(" ", false)
	#for word in words:
		#word = word.strip_edges()
		#if word.length() >= 2 and p_text.contains(word):
			#return true
	# 提取中文双字词进行匹配
	#var bigrams: Array[String] = _extract_chinese_bigrams(p_query)
	#for bigram in bigrams:
		#if p_text.contains(bigram):
			#return true
	
	#return false


# 提取中文双字词
#func _extract_chinese_bigrams(p_text: String) -> Array[String]:
	#var result: Array[String] = []
	#var chars: Array[String] = []
	#for c in p_text:
		#var code: int = c.unicode_at(0)
		#if code >= 0x4E00 and code <= 0x9FFF:
			#chars.append(c)
	
	#for i in range(chars.size() - 1):
		#var bigram: String = chars[i] + chars[i + 1]
		#if not bigram in result:
			#result.append(bigram)
	
	#return result
