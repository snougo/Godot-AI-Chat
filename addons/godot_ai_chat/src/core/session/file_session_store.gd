class_name GAC_FileSessionStore
extends GAC_SessionStore

## 基于 .tres 文件的会话存储适配器。
##
## 只负责持久化；新建、分叉、自动保存和当前会话状态由 GAC_SessionService 负责。


# --- Constants ---

const SessionStorage := preload("res://addons/godot_ai_chat/src/core/session/session_storage.gd")


# --- Public Functions ---

func get_session_dir() -> String:
	return GAC_PluginPaths.SESSION_DIR


func ensure_session_dir() -> void:
	if not DirAccess.dir_exists_absolute(get_session_dir()):
		DirAccess.make_dir_recursive_absolute(get_session_dir())


func list_sessions() -> Array[String]:
	return SessionStorage.get_session_list()


func session_exists(p_path: String) -> bool:
	return FileAccess.file_exists(p_path)


func load_session(p_name: String) -> GAC_ChatSession:
	var path: String = get_session_dir().path_join(p_name)
	if not FileAccess.file_exists(path):
		return null
	
	var resource: Resource = ResourceLoader.load(path)
	if resource is GAC_ChatSession:
		return resource
	return null


func save_session(p_path: String, p_session: GAC_ChatSession) -> bool:
	if p_session == null or p_path.is_empty():
		return false
	ensure_session_dir()
	var err: Error = ResourceSaver.save(p_session, p_path)
	if err != OK:
		GAC_Logger.error("[GameSessionStore] Failed to save session: %s (%s)" % [p_path, error_string(err)])
		return false
	GAC_ToolBox.update_editor_filesystem(p_path)
	return true


func delete_session(p_name: String) -> bool:
	var path: String = get_session_dir().path_join(p_name)
	if not FileAccess.file_exists(path):
		return false
	
	# 回收站只接受全局路径，res:// 必须先转换为系统绝对路径
	var trash_error: Error = OS.move_to_trash(ProjectSettings.globalize_path(path))
	if trash_error != OK:
		GAC_Logger.error("[GameSessionStore] Failed to move session to trash: %s (%s)" % [p_name, error_string(trash_error)])
		return false
	
	GAC_ToolBox.update_editor_filesystem(path)
	return true
