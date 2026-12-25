class_name GAC_ModelClient
extends Node

## 模型调用端口。
##
## 应用层只依赖本类；具体 Provider、HTTP、SSE、JSON 解析全部在适配层完成。
## GDScript 没有 interface，因此使用抽象基类 + 默认失败实现。


# --- Signals ---

signal delta_received(delta: GAC_LLMStreamDelta)
signal request_started


# --- Public Functions ---

func request_stream(p_context: GAC_ModelContext) -> GAC_ModelResponse:
	return GAC_ModelResponse.fail("ModelClient.request_stream() is not implemented")


func request_once(p_context: GAC_ModelContext) -> GAC_ModelResponse:
	return GAC_ModelResponse.fail("ModelClient.request_once() is not implemented")


func cancel_stream() -> void:
	pass


func get_current_model_name() -> String:
	return ""


func set_conversation_session_id(p_session_id: String) -> void:
	pass


## 获取本客户端当前绑定的会话路由 ID（未绑定时返回空串）
func get_conversation_session_id() -> String:
	return ""


func supports_inline_tool_images() -> bool:
	return false
