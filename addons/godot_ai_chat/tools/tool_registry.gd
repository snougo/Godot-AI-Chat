class_name GAC_ToolRegistry
extends RefCounted

## 工具注册表
##
## 负责管理 Main Agent 的核心工具集，并为 Skill Agent 提供技能列表查询。
## Main Agent 不挂载技能，只拥有固定核心工具集。


# --- Public Vars ---

## 存储 Main Agent 的核心工具实例 { "tool_name": tool_instance }
static var main_agent_tools: Dictionary = {}

## 缓存可用技能资源 { "skill_name": skill_resource }
static var available_skills: Dictionary = {}

## 工具运行时依赖（由组装根在启动/重载时设置）
static var runtime_context: GAC_ToolRuntimeContext = null


# --- Public Functions ---

## 由组装根注入工具运行时依赖。
static func set_runtime_context(p_context: GAC_ToolRuntimeContext) -> void:
	runtime_context = p_context


## 只重新扫描技能目录。
static func reload_skills() -> void:
	_scan_skills()


## 初始化：扫描技能 + 加载核心工具
static func load_default_tools() -> void:
	GAC_Logger.debug("[GAC_ToolRegistry] Initializing... Scanning skills and loading core tools.")
	_scan_skills()
	main_agent_tools.clear()
	_load_core_tools()
	GAC_Logger.debug("[GAC_ToolRegistry] Core tools loaded. Total Tools: %d" % main_agent_tools.size())


## 仅重新加载核心工具集（不重扫技能）
## 用于工具配置变更后的即时刷新，避免每次聊天循环都产生 skills 目录扫描 IO
static func reload_core_tools_only() -> void:
	main_agent_tools.clear()
	_load_core_tools()
	# 可观测性：reload 是否真的发生、加载到几个工具，日志里一眼可见
	# （默认日志级别看不到 DEBUG；需要常显可改成 GAC_Logger.info）
	GAC_Logger.debug("[GAC_ToolRegistry] Core tools reloaded. Total Tools: %d" % main_agent_tools.size())


## 获取指定名称的工具实例
## [param p_tool_name]: 工具名称
## [return]: 工具实例；不存在或类型不符时返回 null
static func get_tool(p_tool_name: String) -> GAC_AiTool:
	if main_agent_tools.is_empty():
		load_default_tools()
	
	var tool: Variant = main_agent_tools.get(p_tool_name)
	if tool is GAC_AiTool:
		return tool
	
	return null


## 构建 OpenAI / Gemini 两种格式的工具定义数组
## [param p_tools]: 工具实例字典 { "tool_name": tool_instance }
## [param p_for_gemini]: 是否生成 Gemini 兼容格式（顶展 schema、大写 type）
## [return]: 工具定义数组
static func build_tool_definitions(p_tools: Dictionary, p_for_gemini: bool) -> Array[Dictionary]:
	var definitions: Array[Dictionary] = []
	
	for raw_tool: Variant in p_tools.values():
		if not raw_tool is GAC_AiTool:
			continue
		
		var tool_instance: GAC_AiTool = raw_tool
		var schema: Dictionary = tool_instance.get_parameters_schema()
		
		if p_for_gemini:
			schema = convert_schema_to_gemini(schema)
			definitions.append({
				"name": tool_instance.tool_name,
				"description": tool_instance.tool_description,
				"parameters": schema
			})
		else:
			definitions.append({
				"type": "function",
				"function": {
					"name": tool_instance.tool_name,
					"description": tool_instance.tool_description,
					"parameters": schema
				}
			})
	
	return definitions


## 获取所有工具的定义（用于 API 调用）
static func get_all_tool_definitions(p_for_gemini: bool = false) -> Array[Dictionary]:
	if main_agent_tools.is_empty():
		load_default_tools()
	return build_tool_definitions(main_agent_tools, p_for_gemini)


## 获取所有可用技能的名称
static func get_available_skill_names() -> Array[String]:
	_scan_skills()
	var names: Array[String] = []
	
	for raw_key: Variant in available_skills.keys():
		names.append(String(raw_key))
	
	return names


## 读取指定技能的 Skill 资源（每次读取前重扫技能目录）
## [desc] 技能 .tres 的改动（tools / instruction_file / skill_agent_config_path）无需重载插件即可生效；
##        技能目录只有几个文件夹，重扫成本可忽略
## [param p_skill_name]: 技能名称
## [return]: 技能资源；不存在或类型不符时返回 null
static func get_skill_fresh(p_skill_name: String) -> GAC_AiSkill:
	_scan_skills()
	
	var resource: Variant = available_skills.get(p_skill_name)
	if resource is GAC_AiSkill:
		return resource
	
	return null


## 将 Schema 转换为 Gemini 兼容格式
static func convert_schema_to_gemini(p_schema: Dictionary) -> Dictionary:
	var new_schema: Dictionary = p_schema.duplicate(true)
	
	if new_schema.has("type") and new_schema["type"] is String:
		new_schema["type"] = String(new_schema["type"]).to_upper()
	
	if new_schema.has("properties") and new_schema["properties"] is Dictionary:
		var properties: Dictionary = new_schema["properties"]
		for key: Variant in properties.keys():
			# [防御] 属性 schema 不一定是 Dictionary（如某些自由格式字段），跳过非字典项避免强转报错
			if properties[key] is Dictionary:
				properties[key] = convert_schema_to_gemini(properties[key])
	
	return new_schema


# --- Private Functions ---

static func _scan_skills() -> void:
	available_skills.clear()
	
	if not DirAccess.dir_exists_absolute(GAC_PluginPaths.SKILLS_DIR):
		return
	
	var dir: DirAccess = DirAccess.open(GAC_PluginPaths.SKILLS_DIR)
	if dir:
		dir.list_dir_begin()
		var folder_name: String = dir.get_next()
		while folder_name != "":
			if dir.current_is_dir() and not folder_name.begins_with("."):
				_load_skill_from_folder(GAC_PluginPaths.SKILLS_DIR.path_join(folder_name))
			folder_name = dir.get_next()
		dir.list_dir_end()


static func _load_skill_from_folder(p_folder_path: String) -> void:
	var dir: DirAccess = DirAccess.open(p_folder_path)
	
	if dir:
		dir.list_dir_begin()
		var file_name: String = dir.get_next()
		
		while file_name != "":
			if not dir.current_is_dir() and (file_name.ends_with(".tres") or file_name.ends_with(".res")):
				# CACHE_MODE_IGNORE：直读磁盘真相，避免命中可能已过期的资源缓存，
				# 技能 .tres 的 tools / instruction_file / skill_agent_config_path 改动才能立即生效
				var resource: Resource = ResourceLoader.load(
					p_folder_path.path_join(file_name), "", ResourceLoader.CacheMode.CACHE_MODE_IGNORE)
				if resource is GAC_AiSkill:
					var skill: GAC_AiSkill = resource
					if not skill.skill_name.is_empty():
						available_skills[skill.skill_name] = skill
						GAC_Logger.debug("[GAC_ToolRegistry] -> SUCCESS: Loaded ", skill.skill_name)
					else:
						GAC_Logger.warn("[GAC_ToolRegistry] -> GAC_AiSkill resource has empty skill_name: ", file_name)
				# 非 GAC_AiSkill 的资源（如 GAC_SkillAgentConfig）静默跳过，不再报错
			file_name = dir.get_next()
		
		dir.list_dir_end()


static func _load_core_tools() -> void:
	var config: GAC_MainAgentToolConfig = GAC_MainAgentToolConfig.get_config()
	
	if config == null:
		GAC_Logger.error("[GAC_ToolRegistry] Failed to load GAC_MainAgentToolConfig: %s" % GAC_PluginPaths.MAIN_AGENT_TOOL_CONFIG_PATH)
		return
	if config.tool_scripts.is_empty():
		GAC_Logger.warn("[GAC_ToolRegistry] GAC_MainAgentToolConfig '%s' has no tool_scripts, no tools loaded." % config.config_name)
		return
	for tool_path: String in config.tool_scripts:
		_load_and_register_tool(tool_path)


static func _load_and_register_tool(p_path: String) -> void:
	var tool_path: String = _resolve_tool_path(p_path)
	if tool_path.is_empty():
		GAC_Logger.warn("[GAC_ToolRegistry] Cannot resolve tool path: %s" % p_path)
		return
	if not FileAccess.file_exists(tool_path):
		GAC_Logger.warn("[GAC_ToolRegistry] Tool file not found: %s" % tool_path)
		return
	
	var script: Resource = load(tool_path)
	
	if script == null:
		GAC_Logger.error("[GAC_ToolRegistry] Failed to load script (null): %s" % tool_path)
		return
	
	if not (script is GDScript):
		GAC_Logger.error("[GAC_ToolRegistry] Script is not a GDScript, skipped: %s" % tool_path)
		return
	
	var gd_script: GDScript = script
	var tool_instance: Object = gd_script.new()
	# 脚本编译失败时（最常见原因：它 preload 的文件被移动或删除）new() 会失败并返回 null，
	# 引擎会先打印 "Nonexistent function 'new' in base 'GDScript'"。这里补一句原因，
	# 避免只凭引擎报错去猜，也避免后面误报成「没有继承 GAC_AiTool」。
	# 注意：不要改用 Script.can_instantiate() 判断——它表示"当前是否已就绪可实例化"，
	# 编辑器里刚 load() 的脚本（包括完全正常的）都会返回 false。
	if tool_instance == null:
		GAC_Logger.error("[GAC_ToolRegistry] Tool script failed to compile, skipped: %s (check its preload paths)" % tool_path)
		return
	
	if tool_instance is GAC_AiTool and tool_instance.has_method("execute") and tool_instance.has_method("get_parameters_schema"):
		var tool: GAC_AiTool = tool_instance
		var t_name: String = tool.tool_name
		if not t_name.is_empty():
			if runtime_context != null:
				tool.configure(runtime_context)
			main_agent_tools[t_name] = tool
		else:
			# 静默丢弃会让人误以为「配置没生效」，必须留下痕迹
			GAC_Logger.warn("[GAC_ToolRegistry] Tool script has empty tool_name, skipped (set tool_name in _init()): %s" % tool_path)
	else:
		GAC_Logger.error("[GAC_ToolRegistry] Script does not extend GAC_AiTool, skipped: %s" % tool_path)


# 将工具引用解析为实际脚本路径（兼容 res:// 路径与 uid:// 引用两种存储形式）
static func _resolve_tool_path(p_path: String) -> String:
	if p_path.begins_with("uid://"):
		var uid: int = ResourceUID.text_to_id(p_path)
		return ResourceUID.get_id_path(uid)
	return p_path
