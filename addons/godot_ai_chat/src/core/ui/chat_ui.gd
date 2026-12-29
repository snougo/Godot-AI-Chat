@tool
extends Control

# 主 UI 控制器
# 作为纯响应式视图层，投影 Agent Runtime 的状态（AgentState），管理模型选择与存档交互信号。
# Token 计数的累计逻辑由 TokenUsageTracker 承担，本类只负责渲染。


# --- Signals ---

# 当用户点击发送按钮时发出
signal send_button_pressed(user_prompt: String)
# 当用户在 AI 处理过程中点击排队按钮时发出
signal queue_input_requested(user_prompt: String)
# 当用户点击停止按钮时发出
signal stop_button_pressed
# 当用户点击新聊天按钮时发出
signal new_chat_button_pressed
# 当用户点击压缩按钮时发出
signal compress_button_pressed
# 当用户在设置页面点击保存按钮时发出
signal settings_save_button_pressed
# 当用户点击重新连接按钮时发出
signal reconnect_button_pressed
# 当用户在下拉菜单中选择了不同的 AI 模型时发出
signal model_selection_changed(model_name: String)
# 当用户选择文件路径以保存为 .md 格式后发出
signal save_as_markdown_button_pressed(file_path: String)
# 当用户选择一个聊天存档并点击加载按钮时发出
signal load_chat_button_pressed(session_name: String)
# 当用户点击删除按钮时发出
signal delete_chat_button_pressed(session_name: String)
# 当用户通过 UI 切换工作区时发出
signal workspace_changed(new_path: String)


# --- Constants ---

const SettingsPanel := preload("res://addons/godot_ai_chat/src/core/ui/settings_panel.gd")
const SessionStorage := preload("res://addons/godot_ai_chat/src/core/session/session_storage.gd")
const TokenUsageTracker := preload("res://addons/godot_ai_chat/src/helper/token_usage_tracker.gd")
const AIChatAgentOrchestrator = preload("res://addons/godot_ai_chat/src/core/agent/main_agent_service.gd")

const AgentState = AIChatAgentOrchestrator.AgentState


# --- @onready Vars ---

@onready var _status_label: Label = $TabContainer/Chat/VBoxContainer/StatusLabel
@onready var _chat_turn_display: Label = $TabContainer/Chat/VBoxContainer/InfoContainer/ChatTurnDisplay
@onready var _current_token_usage: Label = $TabContainer/Chat/VBoxContainer/InfoContainer/CurrentTokenUsage

@onready var _workspace_label: Label = $TabContainer/Chat/VBoxContainer/WorkspaceLabel
@onready var _workspace_select_button: Button = $TabContainer/Chat/VBoxContainer/HBoxContainer/WorkspaceSelectButton

@onready var _session_selector: OptionButton = $TabContainer/Chat/VBoxContainer/ChatArchiveContainer/SessionSelector
@onready var _delete_chat_button: Button = $TabContainer/Chat/VBoxContainer/ChatArchiveContainer/DeleteButton
@onready var _load_chat_button: Button = $TabContainer/Chat/VBoxContainer/ChatArchiveContainer/LoadChatButton
@onready var _new_chat_button: Button = $TabContainer/Chat/VBoxContainer/ChatArchiveContainer/NewChatButton
@onready var _compress_button: Button = $TabContainer/Chat/VBoxContainer/ChatArchiveContainer/CompressButton

@onready var _send_button: Button = $TabContainer/Chat/VBoxContainer/HBoxContainer/SendButton
@onready var _save_as_markdown_button: Button = $TabContainer/Chat/VBoxContainer/HBoxContainer/SaveAsMarkdownButton
@onready var _user_input: TextEdit = $TabContainer/Chat/VBoxContainer/UserInput

@onready var _model_selector: OptionButton = $TabContainer/Chat/VBoxContainer/NetworkContainer/ModelSelector
@onready var _model_name_filter_input: LineEdit = $TabContainer/Chat/VBoxContainer/NetworkContainer/ModelNameFilterInput
@onready var _reconnect_button: Button = $TabContainer/Chat/VBoxContainer/NetworkContainer/ReconnectButton

@onready var _error_dialog: AcceptDialog = $AcceptDialog
@onready var _file_dialog: FileDialog = $FileDialog
@onready var _tab_container: TabContainer = $TabContainer

@onready var _allow_editor_script_checkbutton: CheckButton = $TabContainer/Chat/VBoxContainer/InfoContainer/PandoraBox

# 暴露给 Controller 使用的内部节点引用
@onready var _chat_list_container: VBoxContainer = $TabContainer/Chat/VBoxContainer/ChatDisplayView/ScrollContainer/ChatListContainer
@onready var _chat_scroll_container: ScrollContainer = $TabContainer/Chat/VBoxContainer/ChatDisplayView/ScrollContainer
@onready var _settings_panel_node: SettingsPanel = $TabContainer/Settings/SettingsPanel


# --- Public Vars ---

# 当前投影的 Agent 状态
var current_state: AgentState = AgentState.IDLE
# 缓存的模型列表
var model_list: Array[String] = []
# 用于判断是否为首次运行或初始化阶段
var is_first_init: bool = false
# 当前排队的用户输入条数（用于状态栏提示）
var pending_input_count: int = 0


# --- Private Vars ---

# Token 用量累计器
var _token_tracker: TokenUsageTracker = TokenUsageTracker.new()
# 标记当前是否在等待删除确认
var _pending_delete_session_name: String = ""
var _current_session_name: String = ""

# 状态栏当前的自定义文案缓存
# [用途] 排队数量变化时重建状态栏文本，必须沿用调用方传入的 payload，
# 否则会被重置为该状态的默认文案，造成文案跳变
var _status_payload: String = ""

# 外围独立状态：当前是否正在拉取模型列表 / 最近一次模型列表连接是否出错
var _is_connecting_models: bool = false
var _has_connection_error: bool = false


# --- Built-in Functions ---

func _ready() -> void:
	# 被编辑的场景实例（编辑器里打开 chat_ui.tscn）不执行初始化：
	# 否则会把状态文案、Token 提示、会话下拉项等写进节点属性
	if GAC_ToolBox.is_in_edited_scene(self):
		return
	
	_settings_panel_node.settings_saved.connect(_on_settings_save_button_pressed)
	_file_dialog.file_selected.connect(_on_file_selected)
	
	_delete_chat_button.pressed.connect(_on_delete_chat_button_pressed)
	_load_chat_button.pressed.connect(_on_load_chat_button_pressed)
	_new_chat_button.pressed.connect(_on_new_chat_button_pressed)
	_compress_button.pressed.connect(_on_compress_button_pressed)
	
	_model_selector.item_selected.connect(_on_model_selected)
	_model_name_filter_input.text_changed.connect(_on_model_name_filter_text_changed)
	_reconnect_button.pressed.connect(_on_reconnect_button_pressed)
	
	_save_as_markdown_button.pressed.connect(_on_save_as_markdown_button_pressed)
	_send_button.pressed.connect(_on_send_button_pressed)
	_user_input.text_changed.connect(_on_user_input_text_changed)
	# [必须] TextEdit.clear() / 直接赋值 text 走的是 text_set 而非 text_changed，
	# 只连 text_changed 会导致程序化清空输入框后按钮文案滞后（显示 Queue 而实际已是 Stop）
	_user_input.text_set.connect(_on_user_input_text_changed)
	
	_workspace_select_button.pressed.connect(_on_workspace_select_button_pressed)
	_file_dialog.dir_selected.connect(_on_workspace_dir_selected)
	
	var settings: GAC_PluginSettingsConfig = GAC_ToolBox.get_plugin_settings()
	_allow_editor_script_checkbutton.button_pressed = settings.allow_editor_script_execution
	_allow_editor_script_checkbutton.toggled.connect(_on_allow_editor_script_toggled)
	
	update_session_selector()
	reset_token_usage_display()
	apply_agent_state(AgentState.IDLE)
	
	# 初始化工作区显示
	_update_workspace_display(settings.workspace_path)


# --- Public Functions ---

func get_chat_list_container() -> VBoxContainer:
	return _chat_list_container


func get_chat_scroll_container() -> ScrollContainer:
	return _chat_scroll_container


func get_settings_panel() -> SettingsPanel:
	return _settings_panel_node


# 初始化编辑器依赖
func initialize_editor_dependencies(p_editor_filesystem: EditorFileSystem) -> void:
	if not p_editor_filesystem.filesystem_changed.is_connected(_on_filesystem_changed):
		p_editor_filesystem.filesystem_changed.connect(_on_filesystem_changed)


# 投影 Agent Runtime 的运行状态到 UI 控件
func apply_agent_state(p_new_state: AgentState, p_payload: String = "") -> void:
	current_state = p_new_state
	_status_payload = p_payload
	if current_state != AgentState.IDLE:
		_has_connection_error = false
	
	_refresh_ui_controls()


# 在空闲态下仅更新状态栏提示文案（供会话新建/加载/删除等操作反馈使用）
func set_idle_status_text(p_text: String) -> void:
	if current_state != AgentState.IDLE:
		return
	_status_payload = p_text
	_has_connection_error = false
	_refresh_status_bar()


# 当开始拉取模型列表时调用（外围独立状态，不改变 AgentState）
func on_model_list_request_started() -> void:
	_is_connecting_models = true
	_has_connection_error = false
	_refresh_ui_controls()


# 更新模型下拉列表的内容（拉取模型列表成功）
func update_model_list(p_model_names: Array[String]) -> void:
	_is_connecting_models = false
	_has_connection_error = false
	
	if current_state == AgentState.IDLE and not ("No Chat" in _status_payload):
		_status_payload = "Ready"
	
	model_list = p_model_names
	_apply_model_filter()
	_refresh_ui_controls()


# 当获取模型列表请求失败时调用
func get_model_list_request_failed(p_error_message: String) -> void:
	_is_connecting_models = false
	
	# 循环进行中不打断主界面状态栏，仅记录日志
	if current_state != AgentState.IDLE:
		GAC_Logger.warn("[ChatUI] Model list request failed during an active cycle: " + p_error_message)
		_refresh_ui_controls()
		return
	
	_has_connection_error = true
	_status_payload = p_error_message
	_refresh_ui_controls()
	
	if is_first_init:
		_show_error_dialog(p_error_message)
	else:
		is_first_init = true


# 根据文件名同步下拉选择框
func select_session_by_name(p_session_name: String) -> void:
	# 记录当前会话文件名
	_current_session_name = p_session_name
	update_session_selector()
	
	for i in range(_session_selector.get_item_count()):
		if _session_selector.get_item_text(i) == p_session_name:
			_session_selector.select(i)
			return


func update_session_selector() -> void:
	var archives: Array[String] = SessionStorage.get_session_list()
	var previously_selected: String = ""
	
	if _session_selector.selected != -1:
		previously_selected = _session_selector.get_item_text(_session_selector.selected)
	
	_session_selector.clear()
	
	if archives.is_empty():
		_session_selector.disabled = true
	else:
		_session_selector.disabled = false
		var new_selection_index: int = -1
		for i in range(archives.size()):
			var archive_name: String = archives[i]
			_session_selector.add_item(archive_name)
			
			if archive_name == previously_selected:
				new_selection_index = i
		
		if new_selection_index != -1:
			_session_selector.select(new_selection_index)


# 清空用户输入框
func clear_user_input() -> void:
	_user_input.clear()
	# [显式刷新] 不依赖 text_set 信号，避免信号连接缺失时按钮文案滞后
	_refresh_send_button()


# 更新排队中的用户输入条数，同步刷新状态栏提示
# [param p_count]: 排队条数
func update_pending_input_count(p_count: int) -> void:
	pending_input_count = p_count
	_refresh_status_bar()


# 把文本回填到用户输入框（用于未能注入的排队消息）
# [param p_text]: 待回填文本
func restore_user_input(p_text: String) -> void:
	if p_text.strip_edges().is_empty():
		return
	
	# 输入框已有内容时前置拼接，避免覆盖用户新敲的字
	if _user_input.text.strip_edges().is_empty():
		_user_input.text = p_text
	else:
		_user_input.text = p_text + "\n\n" + _user_input.text
	
	_refresh_send_button()


# 更新对话轮数显示
func update_turn_display(p_current_turns: int, p_max_turns: int) -> void:
	if _chat_turn_display:
		_chat_turn_display.text = "Turns: %d / %d" % [p_current_turns, p_max_turns]
		
		if p_current_turns >= p_max_turns:
			_chat_turn_display.modulate = Color(1, 0.6, 0.2)
		else:
			_chat_turn_display.modulate = Color.WHITE


# 准备开始新的请求：结算上一轮
func prepare_for_new_request() -> void:
	_token_tracker.archive_current()
	_refresh_token_display()


# 载入会话时恢复其存档中的累计用量
# [param p_archived]: 存档中的累计用量；新建会话时应传全零
func restore_token_usage(p_archived: Dictionary) -> void:
	_token_tracker.load_archived(p_archived)
	_refresh_token_display()


# 获取当前累计用量的快照，供调用方落库到会话存档
func get_token_usage_snapshot() -> Dictionary:
	return _token_tracker.get_total_usage()


# 更新 UI 界面的 Token 数据
func update_token_usage_display(p_usage: Dictionary) -> void:
	_token_tracker.update_current(p_usage)
	_refresh_token_display()


# 重置 Token 显示
func reset_token_usage_display() -> void:
	_token_tracker.reset()
	_refresh_token_display()


# 显示一个确认/成功对话框
func show_confirmation(p_message: String) -> void:
	_error_dialog.title = "Notification"
	_error_dialog.dialog_text = p_message
	
	if _error_dialog.confirmed.is_connected(_on_delete_confirmed):
		_error_dialog.confirmed.disconnect(_on_delete_confirmed)
		_pending_delete_session_name = ""
	
	_error_dialog.popup_centered()


# --- Private Functions ---

# 统一刷新所有受状态控制的 UI 控件
func _refresh_ui_controls() -> void:
	var is_idle: bool = (current_state == AgentState.IDLE)
	# 循环进行中仍允许编辑输入框，用户可中途补充消息并排队
	var input_editable: bool = is_idle or current_state in [
		AgentState.WAITING_RESPONSE,
		AgentState.STREAMING,
		AgentState.EXECUTING_TOOLS
	]
	
	_user_input.editable = input_editable
	_user_input.caret_blink = input_editable
	
	# 严守单会话规则：只要不处于 IDLE（含 STOPPING 与 COMPRESSING），严禁操作会话存档
	_delete_chat_button.disabled = not is_idle
	_load_chat_button.disabled = not is_idle
	_save_as_markdown_button.disabled = not is_idle
	_new_chat_button.disabled = not is_idle
	_compress_button.disabled = not is_idle
	_session_selector.disabled = (not is_idle) or (_session_selector.get_item_count() == 0)
	_reconnect_button.disabled = (not is_idle) or _is_connecting_models
	
	_refresh_status_bar()
	_refresh_send_button()


# 刷新状态栏文本与颜色
func _refresh_status_bar() -> void:
	_status_label.text = _compose_status_text(_status_payload)
	_status_label.modulate = _get_status_color()


# 把 TokenUsageTracker 的数据渲染到 UI 控件
func _refresh_token_display() -> void:
	var display: Dictionary = _token_tracker.get_display_usage()
	var archived: Dictionary = _token_tracker.get_archived()
	
	# 多数协议在流末尾才下发用量：此时展示区回落为「上一轮」，
	# 标题同步切换并显式标注，避免用户把上一轮数据误读为当前请求
	var section_title: String = "Current Request"
	if _token_tracker.is_showing_last_round():
		section_title = "Last Request (current request not reported yet)"
	
	_current_token_usage.text = "Total Tokens: %d" % _token_tracker.get_display_total()
	_current_token_usage.tooltip_text = "%s:\n - Prompt: %d\n - Completion: %d\n - Total: %d\n\nSession Total:\n - Prompt: %d\n - Completion: %d\n - Total: %d" % [
		section_title,
		int(display.prompt),
		int(display.completion),
		int(display.total),
		int(archived.prompt),
		int(archived.completion),
		int(archived.total)
	]


func _get_default_status_text(p_state: AgentState) -> String:
	match p_state:
		AgentState.IDLE:
			if _is_connecting_models:
				return "Connecting..."
			return "Ready"
		AgentState.WAITING_RESPONSE: return "Waiting for LLM response..."
		AgentState.STREAMING: return "LLM is generating..."
		AgentState.EXECUTING_TOOLS: return "Executing Tools..."
		AgentState.COMPRESSING: return "Compressing context..."
		AgentState.STOPPING: return "Stopping... waiting for the running tool to return."
	return ""


# 组合状态栏文本：默认/自定义文案 + 排队提示
# [param p_payload]: 自定义文案，为空则使用当前状态的默认文案
func _compose_status_text(p_payload: String) -> String:
	var text: String = ""
	if current_state == AgentState.IDLE and _is_connecting_models:
		text = "Connecting..."
	elif not p_payload.is_empty():
		text = p_payload
	else:
		text = _get_default_status_text(current_state)
	
	if pending_input_count > 0:
		text += "  [%d queued]" % pending_input_count
	return text


# 输入框是否有可排队的非空内容
func _has_queueable_text() -> bool:
	return not _user_input.text.strip_edges().is_empty()


# 根据当前状态与输入框内容刷新发送按钮的文案与可用性
# 循环进行中：有输入 → Queue，无输入 → Stop（同一按钮承担两种意图）
func _refresh_send_button() -> void:
	var has_input: bool = _has_queueable_text()
	
	match current_state:
		AgentState.IDLE:
			_send_button.text = "Send"
			_send_button.disabled = _is_connecting_models or _has_connection_error
		AgentState.WAITING_RESPONSE, AgentState.STREAMING, AgentState.EXECUTING_TOOLS:
			_send_button.text = "Queue" if has_input else "Stop"
			_send_button.disabled = false
		AgentState.STOPPING:
			_send_button.text = "Stop"
			_send_button.disabled = true
		AgentState.COMPRESSING:
			_send_button.text = "..."
			_send_button.disabled = true


func _get_status_color() -> Color:
	match current_state:
		AgentState.IDLE:
			if _is_connecting_models:
				return Color.WHITE
			if _has_connection_error:
				return Color.RED
			if "No Chat" in _status_label.text:
				return Color.GOLD
			return Color.WHITE
		AgentState.WAITING_RESPONSE, AgentState.STREAMING:
			return Color.AQUAMARINE
		AgentState.EXECUTING_TOOLS, AgentState.COMPRESSING:
			return Color.GOLD
		AgentState.STOPPING:
			return Color.ORANGE_RED
	return Color.WHITE


func _show_error_dialog(p_msg: String) -> void:
	_error_dialog.title = "Error"
	_error_dialog.dialog_text = p_msg
	# [不要改成 always_on_top] AcceptDialog 构造时即 transient = true，而 transient 与
	# always_on_top 互斥：两者并存会让每次显示/关闭各报一条 ERROR。
	# 这里保持默认 transient —— 附加子窗口本来就在父窗口之上，足以起警示作用；
	# 提示框不需要拖动，因此接受它同屏拖动卡顿的代价。详见 primers/macos_window_notes.md。
	_error_dialog.popup_centered()


# 以「置顶的独立窗口」方式显示提示框
# [param p_dialog]: 待显示的提示框（AcceptDialog / 其子类）
func _show_notice_dialog(p_dialog: Window) -> void:
	p_dialog.show()
	p_dialog.grab_focus()
	_center_over_editor(p_dialog)


# 将窗口居中于编辑器主窗口
# [为什么等一帧] 对话框的最终尺寸要等一次布局才确定，show() 之后立刻取 size 会拿到旧值，
# 居中位置就会偏。
func _center_over_editor(p_dialog: Window) -> void:
	await get_tree().process_frame
	
	if not is_instance_valid(p_dialog) or not p_dialog.visible:
		return
	
	var reference: Window = get_window()
	if reference == null or reference == p_dialog:
		p_dialog.move_to_center()
		return
	
	p_dialog.position = reference.position + (reference.size - p_dialog.size) / 2


func _update_workspace_display(p_path: String) -> void:
	if p_path.is_empty():
		_workspace_label.text = "Please Set Workspace"
		_workspace_label.modulate = Color.GRAY
	else:
		_workspace_label.text = "Current Workspace: " + p_path
		_workspace_label.modulate = Color.WHITE


func _apply_model_filter() -> void:
	var filter_text: String = _model_name_filter_input.text.strip_edges().to_lower()
	var previously_selected: String = ""
	
	if _model_selector.selected != -1:
		previously_selected = _model_selector.get_item_text(_model_selector.selected)
	
	var filtered_models: Array[String] = []
	for model_name: String in model_list:
		if filter_text.is_empty() or model_name.to_lower().contains(filter_text):
			filtered_models.append(model_name)
	
	_model_selector.clear()
	if filtered_models.is_empty():
		_model_selector.add_item("No matching models found")
		_model_selector.disabled = true
		model_selection_changed.emit("")
	else:
		_model_selector.disabled = false
		for name: String in filtered_models:
			_model_selector.add_item(name)
		
		var new_selection_index: int = filtered_models.find(previously_selected)
		if new_selection_index != -1:
			_model_selector.select(new_selection_index)
			_on_model_selected(new_selection_index)
		else:
			_model_selector.select(0)
			_on_model_selected(0)


func _generate_default_filename(p_extension: String) -> String:
	var now: Dictionary = Time.get_datetime_dict_from_system(false)
	var timestamp_str: String = "chat_%d-%02d-%02d_%02d-%02d-%02d" % [now.year, now.month, now.day, now.hour, now.minute, now.second]
	return timestamp_str + p_extension


# --- Signal Callbacks ---

func _on_delete_chat_button_pressed() -> void:
	var selected_index: int = _session_selector.selected
	if selected_index == -1:
		show_confirmation("Please select a chat archive to delete.")
		return
	
	var archive_name: String = _session_selector.get_item_text(selected_index)
	
	_error_dialog.title = "Confirm Delete"
	_error_dialog.dialog_text = "Move '%s' to the system Recycle Bin?\n\nIt can be restored from the Recycle Bin if needed." % archive_name
	
	_pending_delete_session_name = archive_name
	
	if not _error_dialog.confirmed.is_connected(_on_delete_confirmed):
		_error_dialog.confirmed.connect(_on_delete_confirmed)
	
	_error_dialog.popup_centered()


func _on_delete_confirmed() -> void:
	if _pending_delete_session_name.is_empty():
		return
	
	delete_chat_button_pressed.emit(_pending_delete_session_name)
	_pending_delete_session_name = ""


func _on_load_chat_button_pressed() -> void:
	var selected_index: int = _session_selector.selected
	if selected_index == -1:
		show_confirmation("Please select a chat archive to load.")
		return
	var archive_name: String = _session_selector.get_item_text(selected_index)
	load_chat_button_pressed.emit(archive_name)


func _on_new_chat_button_pressed() -> void:
	new_chat_button_pressed.emit()


func _on_compress_button_pressed() -> void:
	compress_button_pressed.emit()


func _on_reconnect_button_pressed() -> void:
	reconnect_button_pressed.emit()


func _on_model_selected(p_index: int) -> void:
	if _model_selector.get_item_count() > p_index and p_index >= 0:
		var model_name: String = _model_selector.get_item_text(p_index)
		model_selection_changed.emit(model_name)


func _on_model_name_filter_text_changed(_new_text: String) -> void:
	_apply_model_filter()


func _on_save_as_markdown_button_pressed() -> void:
	# 与「选择工作区」共用同一个 FileDialog：切模式前清掉上次残留的过滤器与文件名
	_file_dialog.file_mode = FileDialog.FILE_MODE_SAVE_FILE
	_file_dialog.clear_filters()
	_file_dialog.current_file = ""
	_file_dialog.add_filter("*.md", "Markdown File")
	_file_dialog.current_dir = GAC_PluginPaths.SESSION_DIR
	
	# [注意] set_file_mode 会用默认标题覆盖 title，故标题必须在 file_mode 之后设置
	_file_dialog.title = "Select Save Directory"
	
	# 使用当前会话文件名（去掉存档后缀，改为 .md）；get_basename 对新旧后缀都适用
	if not _current_session_name.is_empty():
		_file_dialog.current_file = _current_session_name.get_basename() + ".md"
	else:
		_file_dialog.current_file = _generate_default_filename(".md")
	
	_file_dialog.popup_centered()


func _on_send_button_pressed() -> void:
	if current_state in [AgentState.WAITING_RESPONSE, AgentState.STREAMING, AgentState.EXECUTING_TOOLS]:
		# 循环进行中：有输入则排队，无输入则请求停止
		var queued_prompt: String = _user_input.text.strip_edges()
		if queued_prompt.is_empty():
			stop_button_pressed.emit()
		else:
			queue_input_requested.emit(queued_prompt)
	elif current_state == AgentState.IDLE:
		var user_prompt: String = _user_input.text.strip_edges()
		if not user_prompt.is_empty():
			send_button_pressed.emit(user_prompt)


func _on_user_input_text_changed() -> void:
	_refresh_send_button()


func _on_file_selected(p_path: String) -> void:
	save_as_markdown_button_pressed.emit(p_path)


func _on_settings_save_button_pressed() -> void:
	settings_save_button_pressed.emit()
	if _tab_container:
		_tab_container.current_tab = 0


func _on_filesystem_changed() -> void:
	update_session_selector()


func _on_workspace_select_button_pressed() -> void:
	# 与「导出 Markdown」共用同一个 FileDialog：切模式前清掉上次残留的过滤器与文件名
	_file_dialog.clear_filters()
	_file_dialog.current_file = ""
	_file_dialog.file_mode = FileDialog.FILE_MODE_OPEN_DIR
	# [注意] set_file_mode 会用默认标题覆盖 title，故标题必须在 file_mode 之后设置
	_file_dialog.title = "Select Workspace Directory"
	
	var settings: GAC_PluginSettingsConfig = GAC_ToolBox.get_plugin_settings()
	if not settings.workspace_path.is_empty():
		_file_dialog.current_dir = settings.workspace_path
	
	_file_dialog.popup_centered()


func _on_workspace_dir_selected(p_dir: String) -> void:
	workspace_changed.emit(p_dir)
	_update_workspace_display(p_dir)


func _on_allow_editor_script_toggled(p_toggled_on: bool) -> void:
	var settings: GAC_PluginSettingsConfig = GAC_ToolBox.reload_plugin_settings_from_disk()
	settings.allow_editor_script_execution = p_toggled_on
	ResourceSaver.save(settings, GAC_PluginPaths.SETTINGS_PATH)
