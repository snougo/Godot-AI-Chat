class_name AIChatSessionManager
extends RefCounted

## 会话管理器
##
## 负责聊天会话的创建、加载、删除和自动保存。


# --- Constants ---

const SessionStorage := preload("res://addons/godot_ai_chat/scripts/helper/session_storage.gd")


# --- Public Vars ---

var current_session_path: String = ""


# --- Private Vars ---

var _current_history: ChatMessageHistory = null


# --- Public Functions ---

## 创建新会话
## [return]: 新创建的历史记录对象，失败返回 null
func create_new_session() -> ChatMessageHistory:
	return _save_as_new_session(ChatMessageHistory.new(), "")


## 从已有历史创建新会话（用于上下文压缩后的新会话加载）
## [param p_history]: 预构建好的历史记录对象
## [return]: 保存并绑定后的历史记录对象，失败返回 null
func create_session_from_history(p_history: ChatMessageHistory) -> ChatMessageHistory:
	return _save_as_new_session(p_history, "_compressed")


## 分叉会话：将给定历史保存为新的会话文件
## [param p_history]: 要分叉保存的历史对象
## [return]: 保存并绑定后的历史记录对象，失败返回 null
func fork_session(p_history: ChatMessageHistory) -> ChatMessageHistory:
	return _save_as_new_session(p_history, "")


## 加载会话
## [param p_session_name]: 会话文件名
## [return]: 加载的历史记录对象，失败返回 null
func load_session(p_session_name: String) -> ChatMessageHistory:
	var path: String = PluginPaths.SESSION_DIR.path_join(p_session_name)
	if FileAccess.file_exists(path):
		var resource: Resource = ResourceLoader.load(path)
		
		if resource is ChatMessageHistory:
			_disconnect_auto_save()
			current_session_path = path
			_current_history = resource
			_bind_auto_save(resource)
			_bind_provider_session()
			return resource
	
	return null


## 删除会话（移入系统回收站，之后可从回收站还原）
## [param p_session_name]: 会话文件名
## [return]: 是否删除成功
func delete_session(p_session_name: String) -> bool:
	var archive_path: String = PluginPaths.SESSION_DIR.path_join(p_session_name)
	
	if not FileAccess.file_exists(archive_path):
		return false
	
	# 回收站只接受全局路径，res:// 必须先转换为系统绝对路径
	var trash_error: Error = OS.move_to_trash(ProjectSettings.globalize_path(archive_path))
	
	if trash_error != OK:
		AIChatLogger.error("[AIChatSessionManager] Failed to move session to trash: %s (%s)" % [p_session_name, error_string(trash_error)])
		return false
	
	if current_session_path == archive_path:
		_disconnect_auto_save()
		current_session_path = ""
		_current_history = null
		# 当前会话已删除，清空会话级路由 ID，避免后续请求继续携带失效会话标识
		BaseLLMProvider.set_conversation_session_id("")
	
	ToolBox.update_editor_filesystem(archive_path)
	return true


## 加载最新的会话
## [return]: 加载的历史记录对象，如果没有则返回 null
func load_latest_session() -> ChatMessageHistory:
	var archive_list: Array[String] = SessionStorage.get_session_list()
	if not archive_list.is_empty():
		return load_session(archive_list[0])
	return null


## 检查是否有活动会话
## [return]: 是否有活动会话
func has_active_session() -> bool:
	return not current_session_path.is_empty()


## 保存当前会话
## [param p_history]: 历史记录对象
func save_current_session(p_history: ChatMessageHistory) -> void:
	if not current_session_path.is_empty() and p_history:
		_validate_message_integrity(p_history)
		ResourceSaver.save(p_history, current_session_path)


# --- Private Functions ---

# 将给定历史保存为新的会话文件（生成时间戳文件名 + 躲重名）
# [param p_history]: 要保存的历史对象
# [param p_name_suffix]: 文件名后缀（如 "_compressed"，新建为空串）
# [return]: 保存成功的历史对象，失败返回 null
func _save_as_new_session(p_history: ChatMessageHistory, p_name_suffix: String) -> ChatMessageHistory:
	_ensure_archive_dir()
	_disconnect_auto_save()
	
	var now: Dictionary = Time.get_datetime_dict_from_system(false)
	var base: String = "chat_%d-%02d-%02d_%02d-%02d-%02d%s" % [now.year, now.month, now.day, now.hour, now.minute, now.second, p_name_suffix]
	var path: String = PluginPaths.SESSION_DIR.path_join(base + ".tres")
	var counter: int = 1
	
	while FileAccess.file_exists(path):
		path = PluginPaths.SESSION_DIR.path_join("%s_%d.tres" % [base, counter])
		counter += 1
	
	if ResourceSaver.save(p_history, path) == OK:
		current_session_path = path
		_current_history = p_history
		ToolBox.update_editor_filesystem(path)
		_bind_auto_save(p_history)
		_bind_provider_session()
		return p_history
	
	AIChatLogger.error("[AIChatSessionManager] Failed to save session: %s" % path)
	return null


# 将当前会话文件名同步给 BaseLLMProvider，作为会话级路由标识
# 同一会话（含存档回载）恒定，新建/分叉/压缩产生的新会话自动获得新 ID
func _bind_provider_session() -> void:
	BaseLLMProvider.set_conversation_session_id(current_session_path.get_file())


# 确保存档目录存在
func _ensure_archive_dir() -> void:
	if not DirAccess.dir_exists_absolute(PluginPaths.SESSION_DIR):
		DirAccess.make_dir_recursive_absolute(PluginPaths.SESSION_DIR)


# 断开当前历史绑定的自动保存信号（不置空 _current_history）
func _disconnect_auto_save() -> void:
	if _current_history and _current_history.changed.is_connected(_auto_save):
		_current_history.changed.disconnect(_auto_save)


# 绑定自动保存（保证幂等：已连接则不重复连）
func _bind_auto_save(p_history: ChatMessageHistory) -> void:
	if not p_history.changed.is_connected(_auto_save):
		p_history.changed.connect(_auto_save)


# 自动保存回调
func _auto_save() -> void:
	save_current_session(_current_history)


# 验证消息完整性
func _validate_message_integrity(p_history: ChatMessageHistory) -> void:
	for msg: ChatMessage in p_history.messages:
		if msg.content == null or typeof(msg.content) != TYPE_STRING:
			msg.content = ""


# 将当前会话文件绑定为 opencode 的会话路由 ID（x-opencode-session 的值）
# 同一会话（含存档回载）恒定，新建/分叉/压缩产生的新会话自动获得新 ID；
# 未使用 OpenCode Go 作为 Provider 时，此赋值无任何副作用。
#func _bind_opencode_session() -> void:
#	OpenCodeGoProvider.set_conversation_session_id(current_session_path.get_file())
