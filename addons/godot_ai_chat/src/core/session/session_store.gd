class_name GAC_SessionStore
extends RefCounted

## 会话持久化端口。
##
## 应用层只认识本类；具体使用 .tres、JSONL、SQLite 还是远程数据库由适配器决定。


# --- Public Functions ---

func get_session_dir() -> String:
	return ""


func ensure_session_dir() -> void:
	pass


func list_sessions() -> Array[String]:
	return []


func session_exists(_p_path: String) -> bool:
	return false


func load_session(_p_name: String) -> GAC_ChatSession:
	return null


func save_session(_p_path: String, _p_session: GAC_ChatSession) -> bool:
	return false


func delete_session(_p_name: String) -> bool:
	return false
