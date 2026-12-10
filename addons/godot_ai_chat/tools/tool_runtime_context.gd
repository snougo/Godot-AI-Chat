class_name GAC_ToolRuntimeContext
extends RefCounted

## 工具创建后的依赖容器。
##
## 工具通过反射 new() 创建，无法构造注入；由 GAC_FileToolCatalog 在创建后调用
## tool.configure(runtime)，把需要的能力（技能目录、技能代理启动器等）交给工具。


# --- Public Vars ---

var tool_catalog: GAC_ToolCatalog = null
var skill_catalog: GAC_SkillCatalog = null
var skill_agent_launcher: Object = null
