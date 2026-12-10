class_name GAC_EditorTool
extends GAC_AiTool

## 编辑器工具适配基类。
##
## GAC_AiTool 只保留纯工具契约；路径管控、扩展名白名单等编辑器相关规则放在本类，
## 避免领域层依赖 GAC_ReadonlyZoneConfig / 编辑器文件系统。
##
## 写入检查分两道关卡，均由 GAC_ReadonlyZoneConfig 资源驱动：
## 1. 路径关卡：validate_path_safety() —— 管控区禁写，可配置豁免前缀
## 2. 格式关卡：validate_editable_path() —— 改写已有文件时，扩展名须在白名单内


# --- Public Vars ---

var runtime: GAC_ToolRuntimeContext = null


# --- Public Functions ---

## 供 GAC_FileToolCatalog 在工具实例创建后注入依赖。
func configure(p_runtime: RefCounted) -> void:
	runtime = p_runtime as GAC_ToolRuntimeContext


## 统一的路径安全检查函数（第一道关卡：管控区）
## 返回空字符串表示安全，返回错误信息表示违规。
func validate_path_safety(p_path: String) -> String:
	if p_path.is_empty():
		return "Path is empty."
	
	if not p_path.begins_with("res://"):
		return "Path must start with 'res://'."
	
	var config: GAC_ReadonlyZoneConfig = GAC_ReadonlyZoneConfig.get_config()
	var blocked_pattern: String = config.get_blocked_pattern(p_path)
	if not blocked_pattern.is_empty():
		return "**Security Error**: Operation denied on path '%s'. Because this path is read-only, write operations are prohibited. " % blocked_pattern
	
	return ""


## 统一的改写安全检查函数（路径关卡 + 格式关卡）
func validate_editable_path(p_path: String) -> String:
	var safety_err: String = validate_path_safety(p_path)
	if not safety_err.is_empty():
		return safety_err
	
	var config: GAC_ReadonlyZoneConfig = GAC_ReadonlyZoneConfig.get_config()
	var extension: String = p_path.get_extension().to_lower()
	if not config.is_extension_editable(extension):
		return "Error: '.%s' is not an editable text extension. Supported: %s" % [
			extension, config.get_editable_extensions_text()
		]
	
	return ""
