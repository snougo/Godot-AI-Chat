class_name GAC_ChatView
extends Node

## 聊天视图端口。
##
## 应用层通过本端口驱动视图；具体节点可以是编辑器 Dock、测试替身或其它前端。
## 只定义主循环需要的最小方法集合，不把 UI 细节带进应用层。


# --- Public Functions ---

func get_session() -> GAC_ChatSession:
	return null


func append_user_message(_p_text: String, _p_images: Array = []) -> void:
	pass


func append_tool_message(_p_tool_name: String, _p_content: String, _p_call_id: String,
		_p_image_data: PackedByteArray = PackedByteArray(), _p_image_mime: String = "") -> void:
	pass


func append_error_message(_p_error: String) -> void:
	pass


func flush_stream_buffer() -> void:
	pass


func discard_streaming_message() -> void:
	pass


func detach_streaming_message() -> void:
	pass


func refresh_display() -> void:
	pass


func refresh_last_message_block() -> void:
	refresh_display()
