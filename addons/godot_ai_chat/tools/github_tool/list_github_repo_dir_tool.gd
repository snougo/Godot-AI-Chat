extends GAC_BaseGithubTool

# GitHub 仓库目录结构查看工具
#
# 列出任意公开 GitHub 仓库指定目录（或根目录）下的子目录与文件列表（单层），
# 让 LLM 逐层调查仓库结构。
# 路径参数经过健壮性规范化，支持 'core/'、'/core/'、'./core'、'a//b' 等任意写法。
#
# version 没有硬编码默认值（会随引擎版本过时）：引擎版本由插件动态注入到 Skill Agent 的
# 系统提示词中（Godot Version），由模型据此选择对应的分支 / 标签。


# --- Constants ---

const DEFAULT_REPO: String = "godotengine/godot"


# --- Public Functions ---

func _init() -> void:
	tool_name = "list_github_repo_dir"
	tool_description = "Lists subdirectories and files in a directory of a public GitHub repository. Using `list_github_branches` to get branches first."


func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"repo": {
				"type": "string",
				"description": "GitHub repository in 'owner/repo' format.",
				"default": DEFAULT_REPO
			},
			"path": {
				"type": "string",
				"description": "Directory path inside the repo."
			},
			"version": {
				"type": "string",
				"description": "Git tag, branch or commit hash. Call list_github_branches if unsure a ref exists."
			}
		},
		"required": ["repo", "version"]
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var repo := normalize_repo(str(p_args.get("repo", DEFAULT_REPO)), DEFAULT_REPO)
	if not is_valid_repo(repo):
		return GAC_ToolResult.fail("Error: invalid repo '%s'. Expected format 'owner/repo' with [A-Za-z0-9._-] characters only." % repo)
	
	var path := normalize_path(str(p_args.get("path", "")))
	if not is_valid_path(path):
		return GAC_ToolResult.fail("Error: path contains invalid characters. Allowed: letters, digits, '.', '_', '-', '/'.")
	
	var version := normalize_version(str(p_args.get("version", "")))
	if version.is_empty():
		return GAC_ToolResult.fail("Error: 'version' is required: a git tag, branch or commit hash (letters, digits, '.', '_', '-' only). call list_github_branches if unsure a ref exists.")
	
	return await _list_directory(repo, path, version)


# --- Private Functions ---

# 通过 GitHub API 列出单层目录内容（contents API）
func _list_directory(p_repo: String, p_path: String, p_version: String) -> GAC_ToolResult:
	var display_path: String = p_path if not p_path.is_empty() else "(root)"
	
	var api_path := "/repos/%s/contents" % p_repo
	if not p_path.is_empty():
		api_path += "/" + p_path
	
	api_path += "?ref=%s" % p_version
	var resp: Dictionary = await http_get(API_HOST, api_path)
	
	if resp.has("error") or int(resp.get("code", 0)) != 200:
		return GAC_ToolResult.fail(build_http_error(resp, "Directory '%s/' (repo: %s, version: %s)" % [display_path, p_repo, p_version]))
	
	var json: Variant = JSON.parse_string(resp.body.get_string_from_utf8())
	if json == null or not (json is Array):
		return GAC_ToolResult.fail("Error: Invalid response from GitHub API (path may be a file, not a directory).")
	
	var items: Array = json
	var dir_names: Array[String] = []
	var file_entries: Array[Dictionary] = []
	
	for item in items:
		var entry: Dictionary = item
		var entry_name: String = str(entry.get("name", ""))
		var entry_type: String = str(entry.get("type", ""))
		
		if entry_type == "dir":
			dir_names.append(entry_name + "/")
		elif entry_type == "file":
			file_entries.append({
				"name": entry_name,
				"size_kb": int(entry.get("size", 0) / 1024.0)
			})
	
	dir_names.sort()
	file_entries.sort_custom(func(a: Dictionary, b: Dictionary) -> bool: return str(a["name"]) < str(b["name"]))
	
	var output := "Directory: %s/ (repo: %s, version: %s)\n\n" % [display_path, p_repo, p_version]
	
	output += "Subdirectories (%d):\n" % dir_names.size()
	for dir_name in dir_names:
		output += "  %s\n" % dir_name
	
	output += "\nFiles (%d):\n" % file_entries.size()
	for file_entry in file_entries:
		output += "  %s (%d KB)\n" % [file_entry.name, file_entry.size_kb]
	
	# contents API 每个目录最多返回 1000 条，满额时提示可能被截断
	if items.size() >= 1000:
		output += "\nNote: the GitHub contents API returns at most 1,000 entries per directory; this list may be incomplete.\n"
	
	return GAC_ToolResult.ok(output)
