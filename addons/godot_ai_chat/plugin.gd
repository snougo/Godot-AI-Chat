@tool
extends EditorPlugin

# 插件入口


# --- Constants ---

# 主场景路径
const CHAT_HUB_SCENE_PATH: String = "res://addons/godot_ai_chat/scene/chat_hub.tscn"
# 主 UI 控制器节点
const AI_CHAT_UI = preload("res://addons/godot_ai_chat/src/core/ui/chat_ui.gd")
# 插件图标
const PLUGIN_ICON: Texture2D = preload("res://addons/godot_ai_chat/theme/icons/plugin_icon.svg")
# 导出忽略脚本
const EXPORT_PLUGIN_SCRIPT := preload("res://addons/godot_ai_chat/godot_ai_chat_export_plugin.gd")

# Debug Probe 通道脚本路径（可选依赖：res://debug_probe/ 模块，未安装时跳过注册）
const PROBE_CHANNEL_SCRIPT_PATH: String = "res://debug_probe/probe_channel.gd"


# --- Private Vars ---

# 插件主实例
var _chat_hub_instance: Control = null
# EditorDock 容器
var _godot_ai_chat_dock: EditorDock = null
# 导出自定义插件实例（用于从导出包中排除本插件）
var _export_plugin: EditorExportPlugin = null
# AI Debug Probe 调试通道实例
var _probe_channel: EditorDebuggerPlugin = null
# AI Debug Probe 通道脚本（模块未安装或加载失败时为 null）
var _probe_channel_script: Script = null


# --- Built-in Functions ---

func _enter_tree() -> void:
	# 优先初始化文件系统环境
	# 这必须在实例化任何 UI 或逻辑脚本之前完成，以确保路径有效
	_initialize_plugin_file_environment()
	
	# 提前应用日志开关：GAC_Logger 默认只开 ERROR 通道，
	# 而设置面板要到场景实例化后的 _ready 才会调用 set_flags，
	# 若不在此处提前应用，插件首次启用时 WARN/INFO 级日志会被静默丢弃
	_apply_log_flags()
	
	# 注册 debug probe 模块
	_register_probe_channel()
	
	# 注册导出自定义插件：导出项目时自动排除本插件目录
	_export_plugin = EXPORT_PLUGIN_SCRIPT.new()
	add_export_plugin(_export_plugin)
	
	# 加载并实例化主界面
	var scene: Resource = load(CHAT_HUB_SCENE_PATH)
	if not scene:
		GAC_Logger.error("[Godot AI Chat] Failed to load ChatHub scene at: " + CHAT_HUB_SCENE_PATH)
		return
	
	_chat_hub_instance = scene.instantiate()
	
	# 将界面添加到编辑器停靠栏(旧版API方法)
	#add_control_to_dock(DOCK_SLOT_LEFT_UL, _chat_hub_instance)
	
	# 创建 EditorDock 容器并配置(新版API方法)
	_godot_ai_chat_dock = EditorDock.new()
	_godot_ai_chat_dock.title = "Godot AI Chat"
	_godot_ai_chat_dock.dock_icon = PLUGIN_ICON
	_godot_ai_chat_dock.default_slot = EditorDock.DOCK_SLOT_RIGHT_UL
	_godot_ai_chat_dock.add_child(_chat_hub_instance)
	add_dock(_godot_ai_chat_dock)
	
	# 注入编辑器依赖
	# 获取 AI_CHAT_UI 节点并传递文件系统引用，用于文件选择器等功能
	var chat_ui: AI_CHAT_UI = null
	if _chat_hub_instance.has_method("get_chat_ui"):
		chat_ui = _chat_hub_instance.get_chat_ui()
	else:
		# 兼容性兜底
		chat_ui = _chat_hub_instance.get_node_or_null("ChatUI")
	
	if is_instance_valid(chat_ui):
		var editor_file_system: EditorFileSystem = get_editor_interface().get_resource_filesystem()
		chat_ui.initialize_editor_dependencies(editor_file_system)
	else:
		GAC_Logger.error("[Godot AI Chat] Could not find 'ChatUI' node in ChatHub scene.")


func _exit_tree() -> void:
	if is_instance_valid(_chat_hub_instance):
		# 安全清理：强制停止所有正在进行的网络流和 Agent 工作流
		# 直接调用 ChatHub 的停止逻辑，它会级联取消 GAC_HttpModelClient 和 AgentService
		if _chat_hub_instance.has_method("_on_stop_requested"):
			_chat_hub_instance._on_stop_requested()
		
		# 移除 UI(旧版API方法)
		#remove_control_from_docks(_chat_hub_instance)
		#_chat_hub_instance.queue_free()
		
		# 移除 Dock(新版API方法)
		if is_instance_valid(_godot_ai_chat_dock):
			remove_dock(_godot_ai_chat_dock)
			_godot_ai_chat_dock.queue_free()
			# 统一释放仍在运行的 Skill Agent（它们挂在编辑器 root 上，不随 Dock 释放）
			GAC_SkillAgentOrchestrator.cancel_all()
			_godot_ai_chat_dock = null
	
	# 注意：GAC_ToolRegistry 是静态的，不需要显式清理，
	# 重新启用插件时会覆盖注册，这是安全的。
	
	_unregister_probe_channel()
	
	# 注销导出自定义插件
	if _export_plugin != null:
		remove_export_plugin(_export_plugin)
		_export_plugin = null
	
	GAC_Logger.info("[Godot AI Chat] Plugin disabled.")


# --- Private Functions ---

# 初始化插件需要的文件和文件夹
func _initialize_plugin_file_environment() -> void:
	# 确保插件配置文件存在
	# 如果不存在则创建
	if not FileAccess.file_exists(GAC_PluginPaths.SETTINGS_PATH):
		# GAC_ToolBox.get_plugin_settings() 内部会创建对应的文件夹和默认的插件设置文件并调用 update_file
		GAC_ToolBox.get_plugin_settings() # 这会创建默认文件
		GAC_Logger.info("[Godot AI Chat] Settings file not found, creating default...")
	
	# 确保对话存档目录存在
	if not DirAccess.dir_exists_absolute(GAC_PluginPaths.SESSION_DIR):
		DirAccess.make_dir_recursive_absolute(GAC_PluginPaths.SESSION_DIR)
		# 临时workaround代码，等到 https://github.com/godotengine/godot/issues/123650 这个issue修复后可移除
		# 4.8正式版已发布，该issue已修复
		#await get_tree().create_timer(5.0).timeout
		
		var editor_file_system: EditorFileSystem = get_editor_interface().get_resource_filesystem()
		editor_file_system.scan()
		GAC_Logger.info("[Godot AI Chat] Initializing plugin file environment (First Run Scan)...")


# 从插件设置中读取日志位掩码并立即应用到 GAC_Logger
# 设置面板的 UI 初始化晚于探针注册，这里提前应用可避免早期日志被默认开关吞掉
func _apply_log_flags() -> void:
	var plugin_settings: GAC_PluginSettingsConfig = GAC_ToolBox.get_plugin_settings()
	if plugin_settings == null:
		return
	
	GAC_Logger.set_flags(plugin_settings.log_flags)


# 注册 AI Debug Probe 的调试器通道：游戏侧探针（res://debug_probe/）靠它收发消息
# 该模块属于可选依赖：未安装或加载失败时只记录日志并跳过，不影响插件其余功能
func _register_probe_channel() -> void:
	if not ResourceLoader.exists(PROBE_CHANNEL_SCRIPT_PATH):
		GAC_Logger.warn("[Godot AI Chat] Debug Probe module not found, Please get the module from https://github.com/snougo/Godot-AI-Chat and Enable plugin again.")
		return
	
	_probe_channel_script = load(PROBE_CHANNEL_SCRIPT_PATH) as Script
	if _probe_channel_script == null:
		GAC_Logger.warn("[Godot AI Chat] Failed to load probe channel script: " + PROBE_CHANNEL_SCRIPT_PATH)
		return
	
	var channel: EditorDebuggerPlugin = _probe_channel_script.new() as EditorDebuggerPlugin
	if channel == null:
		# new() 返回 null 通常意味着脚本编译失败（最常见原因：它 preload 的文件被移动或删除），
		# 而不是类型不符。不要改用 Script.can_instantiate() 判断——它表示"当前是否已就绪可实例化"，
		# 编辑器里刚 load() 的正常脚本也会返回 false。
		GAC_Logger.warn("[Godot AI Chat] Probe channel script failed to compile or is not an EditorDebuggerPlugin, skipped: " + PROBE_CHANNEL_SCRIPT_PATH)
		_probe_channel_script = null
		return
	
	_probe_channel = channel
	# 回填静态引用：游戏侧探针通过 ProbeChannel.instance 反查编辑器侧通道
	# 注意用 set() 赋值，因为此处的类型是基类 Script，静态类型下无法直接访问 instance 成员
	_probe_channel_script.set("instance", _probe_channel)
	add_debugger_plugin(_probe_channel)


func _unregister_probe_channel() -> void:
	if _probe_channel != null:
		remove_debugger_plugin(_probe_channel)
		_probe_channel = null
	
	# 只有脚本加载成功过才需要清理其静态引用
	if _probe_channel_script != null:
		_probe_channel_script.set("instance", null)
		_probe_channel_script = null
