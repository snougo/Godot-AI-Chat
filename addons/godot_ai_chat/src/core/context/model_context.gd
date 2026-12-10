class_name GAC_ModelContext
extends RefCounted

## 一次模型请求所需的完整上下文。
##
## 这是应用层与模型适配层之间的唯一请求对象：
## - messages 是已经组装好的消息序列；
## - tools 是本次请求允许模型调用的工具实例；
## - provider_* / model_name / temperature / timeout_s 描述本次请求的传输配置。


# --- Public Vars ---

var messages: Array[GAC_ChatMessage] = []
var tools: Array[GAC_AiTool] = []
var provider_type: String = ""
var api_base_url: String = ""
var api_key: String = ""
var model_name: String = ""
var temperature: float = 1.0
var stream: bool = true
var timeout_s: int = 0
var conversation_session_id: String = ""
