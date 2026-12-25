class_name GAC_SkillCatalog
extends RefCounted

## 技能目录端口。


# --- Public Functions ---

func get_skill(_p_name: String) -> GAC_AiSkill:
	return null


func get_skill_names() -> Array[String]:
	return []


func get_instruction(_p_name: String) -> String:
	return ""


func create_tools(_p_name: String) -> Dictionary:
	return {}


func reload() -> void:
	pass
