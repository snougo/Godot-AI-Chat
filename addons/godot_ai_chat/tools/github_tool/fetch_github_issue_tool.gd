extends GAC_BaseGithubTool

# GitHub Issue 详情工具
#
# 按编号获取单个 issue（对 PR 同样有效）的标题、状态、标签、里程碑、时间与正文，
# 并可选择连带抓取讨论评论。
# 与 fetch_github_pr_* 系列互补：那些工具走 /pulls 端点，本工具走 /issues 端点。

# --- Constants ---

const DEFAULT_REPO: String = "godotengine/godot"
const DEFAULT_COMMENTS_LIMIT: int = 20
const MAX_COMMENTS_LIMIT: int = 100
const DEFAULT_MAX_LENGTH: int = 30000


# --- Public Functions ---

func _init() -> void:
	tool_name = "fetch_github_issue"
	tool_description = "Fetches a single GitHub issue (also works for pull requests) by number: title, state, labels, milestone, body, and optionally its discussion comments."


func get_parameters_schema() -> Dictionary:
	return {
		"type": "object",
		"properties": {
			"repo": {
				"type": "string",
				"description": "GitHub repository in 'owner/repo' format.",
				"default": DEFAULT_REPO
			},
			"issue": {
				"type": "integer",
				"description": "Issue (or pull request) number, e.g. 113290."
			},
			"include_comments": {
				"type": "boolean",
				"description": "Also fetch the discussion comments of the issue. Default: false.",
				"default": false
			},
			"comments_limit": {
				"type": "integer",
				"description": "Maximum number of comments to fetch when 'include_comments' is true (max 100). Default: 20.",
				"default": DEFAULT_COMMENTS_LIMIT
			},
			"max_length": {
				"type": "integer",
				"description": "Maximum character length of the returned content. Default: 30000.",
				"default": DEFAULT_MAX_LENGTH
			}
		},
		"required": ["repo", "issue"]
	}


func execute(p_args: Dictionary) -> GAC_ToolResult:
	var repo := normalize_repo(str(p_args.get("repo", DEFAULT_REPO)), DEFAULT_REPO)
	if not is_valid_repo(repo):
		return GAC_ToolResult.fail("Error: invalid repo '%s'. Expected format 'owner/repo' with [A-Za-z0-9._-] characters only." % repo)
	
	var issue_number := int(p_args.get("issue", 0))
	if issue_number <= 0:
		return GAC_ToolResult.fail("Error: must provide a valid 'issue' number.")
	
	var comments_limit := int(p_args.get("comments_limit", DEFAULT_COMMENTS_LIMIT))
	if comments_limit <= 0:
		comments_limit = DEFAULT_COMMENTS_LIMIT
	comments_limit = mini(comments_limit, MAX_COMMENTS_LIMIT)
	
	var max_length := int(p_args.get("max_length", DEFAULT_MAX_LENGTH))
	if max_length <= 0:
		max_length = DEFAULT_MAX_LENGTH
	
	return await _fetch_issue(repo, issue_number, bool(p_args.get("include_comments", false)), comments_limit, max_length)


# --- Private Functions ---

# 抓取 issue 详情（可选连带评论）
# [返回] GAC_ToolResult —— 错误一律用 GAC_ToolResult.fail()
func _fetch_issue(p_repo: String, p_issue_number: int, p_include_comments: bool, p_comments_limit: int, p_max_length: int) -> GAC_ToolResult:
	var resp: Dictionary = await http_get(API_HOST, "/repos/%s/issues/%d" % [p_repo, p_issue_number])
	
	if resp.has("error"):
		return GAC_ToolResult.fail("Error: " + str(resp.error))
	
	var code: int = resp.code
	var raw_body: String = resp.body.get_string_from_utf8()
	var api_message := _extract_api_message(raw_body)
	var limit_suffix: String = describe_rate_limit(resp.get("headers", {}))
	
	if code == 404:
		return GAC_ToolResult.fail("Error: HTTP 404. Issue #%d not found in '%s' (wrong number, or issues are disabled for that repository). API message: %s" % [p_issue_number, p_repo, api_message])
	if code == 410:
		return GAC_ToolResult.fail("Error: HTTP 410. Issues are disabled for '%s'." % p_repo)
	if code == 403 or code == 429:
		return GAC_ToolResult.fail("Error: HTTP %d - GitHub refused the request (rate limit or access restriction, NOT a wrong path). Unauthenticated quotas are shared per IP (core: 60 requests/hour). Wait before retrying.%s API message: %s" % [code, limit_suffix, api_message])
	if code != 200:
		return GAC_ToolResult.fail(build_http_error(resp, "Issue #%d (repo: %s)" % [p_issue_number, p_repo]))
	
	var json: Variant = JSON.parse_string(raw_body)
	if json == null or not (json is Dictionary):
		return GAC_ToolResult.fail("Error: invalid JSON response from GitHub API.")
	
	# 显式收窄为 Dictionary，避免把 Variant 传进强类型形参
	var data: Dictionary = json
	var output := _format_issue(data)
	
	if p_include_comments:
		output += await _fetch_comments(p_repo, p_issue_number, p_comments_limit)
	
	return GAC_ToolResult.ok(truncate_text(output, p_max_length))


# 从 GitHub 错误响应中提取 message 字段（回显限流/权限/参数错误原因）
func _extract_api_message(p_raw_body: String) -> String:
	var json: Variant = JSON.parse_string(p_raw_body)
	if json is Dictionary:
		var data: Dictionary = json
		return str(data.get("message", p_raw_body.left(200)))
	return p_raw_body.left(200)


# 格式化 issue 主体信息
func _format_issue(p_json: Dictionary) -> String:
	var labels: Array[String] = []
	for raw_label in p_json.get("labels", []):
		if raw_label is Dictionary:
			var label: Dictionary = raw_label
			labels.append(str(label.get("name", "")))
	
	var label_text := "-"
	if not labels.is_empty():
		label_text = ", ".join(PackedStringArray(labels))
	
	# user / milestone 在 GitHub 响应中可能显式为 null（已注销账号、未设置里程碑）
	var user: Dictionary = get_dict_field(p_json, "user")
	var milestone: Dictionary = get_dict_field(p_json, "milestone")
	# body 为空描述时同样为 null，避免输出 "<null>"
	var body_value: Variant = p_json.get("body")
	var body_text: String = body_value if body_value is String else ""
	
	var output := "Issue #%d: %s\n" % [int(p_json.get("number", 0)), str(p_json.get("title", ""))]
	output += "State: %s" % str(p_json.get("state", "?"))
	
	if p_json.has("state_reason") and p_json.get("state_reason") != null:
		output += " (%s)" % str(p_json.get("state_reason"))
	
	output += "\n"
	output += "Labels: %s\n" % label_text
	output += "Author: @%s | created: %s | updated: %s | comments: %d\n" % [
		str(user.get("login", "?")),
		str(p_json.get("created_at", "")).left(10),
		str(p_json.get("updated_at", "")).left(10),
		int(p_json.get("comments", 0))
	]
	
	if not milestone.is_empty():
		output += "Milestone: %s\n" % str(milestone.get("title", ""))
	if p_json.has("pull_request"):
		output += "Type: pull request%s\n" % (" (draft)" if bool(p_json.get("draft", false)) else "")
	
	output += "URL: %s\n" % str(p_json.get("html_url", ""))
	output += "\n--- Body ---\n%s\n" % body_text
	return output


# 抓取讨论评论（失败时以提示形式附加，不影响主体信息）
# [返回] String —— 本函数的返回值会被拼接进 issue 正文，因此这里 return 字符串是正确的
func _fetch_comments(p_repo: String, p_issue_number: int, p_comments_limit: int) -> String:
	var api_path := "/repos/%s/issues/%d/comments?per_page=%d" % [p_repo, p_issue_number, p_comments_limit]
	var resp: Dictionary = await http_get(API_HOST, api_path)
	
	if resp.has("error") or int(resp.get("code", 0)) != 200:
		return "\n--- Comments ---\n(unavailable: %s)\n" % build_http_error(resp, "Comments of issue #%d (repo: %s)" % [p_issue_number, p_repo])
	
	var json: Variant = JSON.parse_string(resp.body.get_string_from_utf8())
	if json == null or not (json is Array):
		return "\n--- Comments ---\n(unavailable: invalid JSON)\n"
	
	var comments: Array = json
	var output := "\n--- Comments (%d, oldest first) ---\n\n" % comments.size()
	for item in comments:
		if not (item is Dictionary):
			continue
		var comment: Dictionary = item
		var user: Dictionary = get_dict_field(comment, "user")
		var body_value: Variant = comment.get("body")
		var body_text: String = body_value if body_value is String else ""
		output += "--- @%s (%s) ---\n%s\n\n" % [
			str(user.get("login", "?")),
			str(comment.get("created_at", "")).left(10),
			body_text
		]
	
	return output
