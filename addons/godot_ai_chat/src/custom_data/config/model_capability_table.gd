@tool
class_name GAC_ModelCapabilityTable
extends Resource

## 全局模型能力表（视觉能力白名单）
##
## 唯一数据来源：用户手工维护（本资源对应的 .tres 文件，随插件版本分发）。
## 语义：entries 中 supports_image = true 的条目表示「该模型支持图片输入」；
##       未登记（或登记为 false）的模型一律视为纯文本，图片会被从请求中剥离。
##
## GAC_BaseLLMProvider.build_request_body（模板方法）会自动查询本表：
## - 命中且 supports_image=true → 保留图片
## - 未登记 / 登记为 false   → 剥离图片，并通过 GAC_Logger.warn 提示补登
##
## [设计取舍] 代码中不内置任何模型能力知识（旧版 TEXT_ONLY_MODELS 已移除），
## 避免某一端点的数据跨 Provider 生效（同一模型名在不同端点下能力可能不同，例如 glm-5.3）。
## [默认不支持] 宁可要求用户补登记，也不把图片发给未确认支持的模型导致网关挂起/无限等待。
## 新模型发布后若未及时登记，用户首次发图时会收到提示。
##
## 本资源不存在时自动创建为空表（不含任何条目），需用户自行登记。


# --- @export Vars ---

## 模型能力条目列表（强类型，每条含模型名 + 图片能力）
@export var entries: Array[GAC_ModelCapabilityEntry] = []


# --- Public Functions ---

## 获取全局能力表实例（不存在时自动创建并保存为空表）
static func get_table() -> GAC_ModelCapabilityTable:
	var path: String = GAC_PluginPaths.MODEL_CAPABILITY_TABLE_PATH
	if ResourceLoader.exists(path):
		return ResourceLoader.load(path, "", ResourceLoader.CacheMode.CACHE_MODE_IGNORE) as GAC_ModelCapabilityTable
	
	var table := GAC_ModelCapabilityTable.new()
	table._fill_defaults()
	ResourceSaver.save(table, path)
	GAC_ToolBox.update_editor_filesystem(path)
	GAC_Logger.info("[GAC_ModelCapabilityTable] Created empty capability table at " + path + " — models not listed there will be treated as text-only.")
	return table


## 查询模型图片能力（三态）
## [return]: true = 已登记且支持图片；false = 已登记且不支持；null = 未登记
## [注] 同一模型在表中重复登记时，以先出现的条目为准
static func query_image_capability(p_model_name: String) -> Variant:
	if p_model_name.is_empty():
		return null
	
	var table: GAC_ModelCapabilityTable = get_table()
	var normalized_actual: String = _normalize_model_name(p_model_name)
	
	for entry in table.entries:
		if _normalize_model_name(entry.model_name) == normalized_actual:
			return entry.supports_image
	
	return null


## 查询模型是否支持图片输入
## 未登记一律返回 false（删除策略：未确认支持的一律按纯文本处理）
## 需要区分「已登记为不支持」与「未登记」时，请改用 query_image_capability()
static func supports_image_input(p_model_name: String) -> bool:
	var capability: Variant = query_image_capability(p_model_name)
	return false if capability == null else bool(capability)


## 模型名归一化（供外部复用，规则见 _normalize_model_name）
static func normalize_model_name(p_name: String) -> String:
	return _normalize_model_name(p_name)


# --- Private Functions ---

# 初始创建时为空表：能力归属为用户手工维护，代码不再内置模型知识
func _fill_defaults() -> void:
	entries.clear()


# 归一化模型名：
# 1. 去首尾空白 + 转小写（大小写不敏感匹配）
# 2. 剥离 provider 前缀（"/" 或 ":" 分隔的最后一段）
# 3. 剥离末尾版本/日期戳后缀（-YYYYMMDD 或 -YYYY-MM-DD，循环支持多层）
# 例: "DeepSeek-AI/deepseek-v4-flash-20260820" -> "deepseek-v4-flash"
# 例: "openai/gpt-4-turbo-2024-04-09"          -> "gpt-4-turbo"
# 不做子串模糊匹配（contains），避免误命中（如 "xxx-deepseek-v4-flash-lite"）
static func _normalize_model_name(p_name: String) -> String:
	var name: String = p_name.strip_edges().to_lower()
	var slash_idx: int = name.rfind("/")
	
	if slash_idx != -1:
		name = name.substr(slash_idx + 1)
	
	var colon_idx: int = name.rfind(":")
	if colon_idx != -1:
		name = name.substr(colon_idx + 1)
	
	# 剥离末尾日期戳（-YYYYMMDD 或 -YYYY-MM-DD），循环处理多层后缀
	var suffix_regex := RegEx.create_from_string("-(\\d{8}|\\d{4}-\\d{2}-\\d{2})$")
	var match_result := suffix_regex.search(name)
	
	while match_result != null:
		name = name.substr(0, match_result.get_start())
		match_result = suffix_regex.search(name)
	
	return name
