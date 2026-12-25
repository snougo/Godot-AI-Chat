class_name GAC_ModelResponse
extends RefCounted

## 一次模型请求的统一结果。
##
## 应用层只读取本对象，不接触厂商 JSON、HTTP 状态或 SSE 细节。


# --- Public Vars ---

var success: bool = false
var error: String = ""
var error_kind: String = "runtime"
var status_code: int = 0
var retry_after_s: float = -1.0
var message: GAC_ChatMessage = null
var usage: Dictionary = {}


# --- Public Functions ---

static func ok(p_message: GAC_ChatMessage = null, p_usage: Dictionary = {}) -> GAC_ModelResponse:
	var result := GAC_ModelResponse.new()
	result.success = true
	result.message = p_message
	result.usage = p_usage
	return result


static func fail(p_error: String, p_kind: String = "runtime") -> GAC_ModelResponse:
	var result := GAC_ModelResponse.new()
	result.success = false
	result.error = p_error
	result.error_kind = p_kind
	return result
