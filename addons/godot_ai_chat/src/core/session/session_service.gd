class_name GAC_SessionService
extends RefCounted

## 会话生命周期服务。
##
## 负责新建、加载、分叉、删除、自动保存和当前会话状态；
## 文件读写全部委托给 GAC_SessionStore 端口，本类不直接操作 ResourceSaver/FileAccess。


# --- Public Vars ---

var current_session_path: String = ""


# --- Private Vars ---

var _store: GAC_SessionStore
var _session_id_sink: Callable
var _current_session: GAC_ChatSession = null


# --- Built-in Functions ---

func _init(p_store: GAC_SessionStore, p_session_id_sink: Callable = Callable()) -> void:
	_store = p_store
	_session_id_sink = p_session_id_sink


# --- Public Functions ---

## 创建新会话
## [return]: 新创建的会话对象，失败返回 null
func create_new_session() -> GAC_ChatSession:
	return _save_as_new_session(GAC_ChatSession.new(), "")


## 从已有会话创建新会话（用于上下文压缩后的新会话加载）
## [param p_session]: 预构建好的会话对象
## [return]: 保存并绑定后的会话对象，失败返回 null
func create_session_from_history(p_session: GAC_ChatSession) -> GAC_ChatSession:
	return _save_as_new_session(p_session, "_compressed")


## 分叉会话：将给定会话保存为新的会话文件
## [param p_session]: 要分叉保存的会话对象
## [return]: 保存并绑定后的会话对象，失败返回 null
func fork_session(p_session: GAC_ChatSession) -> GAC_ChatSession:
	return _save_as_new_session(p_session, "")


## 加载会话
## [param p_session_name]: 会话文件名
## [return]: 加载的会话对象，失败返回 null
func load_session(p_session_name: String) -> GAC_ChatSession:
	var session: GAC_ChatSession = _store.load_session(p_session_name)
	if session == null:
		return null
	
	_disconnect_auto_save()
	current_session_path = _store.get_session_dir().path_join(p_session_name)
	_current_session = session
	_bind_auto_save(session)
	_bind_provider_session()
	return session


## 删除会话（移入系统回收站，之后可从回收站还原）
## [param p_session_name]: 会话文件名
## [return]: 是否删除成功
func delete_session(p_session_name: String) -> bool:
	var archive_path: String = _store.get_session_dir().path_join(p_session_name)
	
	if not _store.delete_session(p_session_name):
		return false
	
	if current_session_path == archive_path:
		_disconnect_auto_save()
		current_session_path = ""
		_current_session = null
		# 当前会话已删除，清空会话级路由 ID，避免后续请求继续携带失效会话标识
		_set_session_routing_id("")
	
	return true


## 加载最新的会话
## [return]: 加载的会话对象，如果没有则返回 null
func load_latest_session() -> GAC_ChatSession:
	var archive_list: Array[String] = _store.list_sessions()
	if not archive_list.is_empty():
		return load_session(archive_list[0])
	return null


## 检查是否有活动会话
func has_active_session() -> bool:
	return not current_session_path.is_empty()


## 保存当前会话
## [param p_session]: 会话对象
func save_current_session(p_session: GAC_ChatSession) -> void:
	if not current_session_path.is_empty() and p_session:
		_validate_message_integrity(p_session)
		_store.save_session(current_session_path, p_session)


# --- Private Functions ---

# 将给定会话保存为新的会话文件（生成时间戳文件名 + 躲重名）
# [param p_session]: 会话对象
# [param p_name_suffix]: 文件名后缀（如 "_compressed"，新建为空串）
# [return]: 保存成功的会话对象，失败返回 null
func _save_as_new_session(p_session: GAC_ChatSession, p_name_suffix: String) -> GAC_ChatSession:
	_store.ensure_session_dir()
	_disconnect_auto_save()
	
	var now: Dictionary = Time.get_datetime_dict_from_system(false)
	var base: String = "chat_%d-%02d-%02d_%02d-%02d-%02d%s" % [
		now.year, now.month, now.day, now.hour, now.minute, now.second, p_name_suffix
	]
	var path: String = _store.get_session_dir().path_join(base + GAC_PluginPaths.SESSION_EXT)
	var counter: int = 1
	
	while _store.session_exists(path):
		path = _store.get_session_dir().path_join("%s_%d%s" % [base, counter, GAC_PluginPaths.SESSION_EXT])
		counter += 1
	
	if _store.save_session(path, p_session):
		current_session_path = path
		_current_session = p_session
		_bind_auto_save(p_session)
		_bind_provider_session()
		return p_session
	
	GAC_Logger.error("[GAC_SessionService] Failed to save session: %s" % path)
	return null


# 将当前会话文件名同步给 GAC_BaseLLMProvider，作为会话级路由标识
# 同一会话（含存档回载）恒定，新建/分叉/压缩产生的新会话自动获得新 ID
func _bind_provider_session() -> void:
	_set_session_routing_id(current_session_path.get_file())


func _set_session_routing_id(p_session_id: String) -> void:
	if _session_id_sink.is_valid():
		_session_id_sink.call(p_session_id)


# 断开当前会话绑定的自动保存信号（不置空 _current_session）
func _disconnect_auto_save() -> void:
	if _current_session and _current_session.changed.is_connected(_auto_save):
		_current_session.changed.disconnect(_auto_save)


# 绑定自动保存（保证幂等：已连接则不重复连）
func _bind_auto_save(p_session: GAC_ChatSession) -> void:
	if not p_session.changed.is_connected(_auto_save):
		p_session.changed.connect(_auto_save)


# 自动保存回调
func _auto_save() -> void:
	save_current_session(_current_session)


# 验证消息完整性
func _validate_message_integrity(p_session: GAC_ChatSession) -> void:
	for msg: GAC_ChatMessage in p_session.messages:
		if msg.content == null or typeof(msg.content) != TYPE_STRING:
			msg.content = ""
