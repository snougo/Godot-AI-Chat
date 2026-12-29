# 会话检索工具使用说明

本文档对应 `res://addons/godot_ai_chat/skills/chat_history_researcher`，说明如何从历史对话存档中检索内容。

## 存档位置与命名

- 目录：`res://addons/godot_ai_chat/chat_sessions/`
- 文件名：`chat_YYYY-MM-DD_HH-MM-SS.res`（创建时刻）；压缩生成的会话带 `_compressed` 后缀，重名时追加 `_1`、`_2`
- 文件格式：二进制 `.res`（图片字节原样存储，不可文本阅读；读内容请用下面三个工具）
- 每个文件是一个 `GAC_ChatSession` 资源，核心是 `messages` 数组（元素为 `GAC_ChatMessage`）

## 消息结构（检索时需要知道的字段）

| 字段 | 说明 |
|---|---|
| `role` | `user` / `assistant` / `tool` / `system` |
| `content` | 正文；`tool` 消息里就是工具回执 |
| `reasoning_content` | 思考内容（预览只显示占位标记，不显示内容） |
| `name` | `tool` 消息记录工具名 |
| `tool_calls` | 仅 `assistant` 有：`[{ "id": ..., "type": "function", "function": { "name": ..., "arguments": "<JSON 字符串>" } }]` |
| `tool_call_id` | 仅 `tool` 有：对应 `tool_calls[].id`，是「调用 ↔ 回执」的配对键 |
| `images` / `metadata` | 二进制图片与协议元数据（预览只显示数量 / 模型名） |

## 工具一览

| 工具 | 用途 | 输出特点 |
|---|---|---|
| `list_folder` | 列出 `chat_sessions` 目录 → 拿到会话文件名 | 文件名列表 |
| `read_chat_session` | **预览**整份会话：逐条消息 + 工具名称 + tool call id | 工具入参与回执被剔除 |
| `search_chat_sessions` | 按关键词（大小写不敏感）搜消息正文，返回会话名 + 消息索引 + 片段 | 命中列表 |
| `read_chat_tool_call` | 按 `tool_call_id` 读取**单次工具调用的完整内容**（入参 + 回执） | 不裁剪，可分页 |

## read_chat_session（预览）

参数：`session`（必填）、`start_index`（默认 0）、`message_count`（默认 0 = 预算内尽可能多）。

输出样式：

```
Session: chat_2026-12-27_14-30-36.res | messages: 42 | turns: 5
[PREVIEW] Tool-call arguments and tool results are stripped — only tool names and tool call IDs remain. Read one tool call in full with read_chat_tool_call(session, tool_call_id).
[PARTIAL] Showing messages #0-#4 of 42 (output budget reached). Continue: start_index=5

--- #0 user ---
进入工作区

--- #1 assistant (model: deepseek-v4.1-flash) ---
我先看一下目录结构。
tool_calls:
  - list_folder  id=call_24d738c8e66b4acda992cf24
  - check_readonly_zone  id=call_73715849a0c9472f9788d669

--- #2 tool (list_folder) id=call_24d738c8e66b4acda992cf24 ---
(result stripped)

--- #3 tool (check_readonly_zone) id=call_73715849a0c9472f9788d669 ---
(result stripped)

--- #4 assistant (model: deepseek-v4.1-flash) ---
已进入工作区…(+180 chars omitted)
```

要点：

- 工具调用的解析见 `assistant` 块里的 `tool_calls:` 列表，每行是「工具名 + `id=`」；`tool` 块的标题里同样带 `id=`（同一 id 即同一次调用）。
- 工具回执一律显示为 `(result stripped)`，内容需要另用 `read_chat_tool_call` 取。
- `assistant` / `user` 正文有长度上限，超出处标注 `…(+N chars omitted)`；`[reasoning omitted]` 表示该消息有思考内容但未展开；`[N image(s) attached — binary, not included]` 表示有图片。
- 预览不显示 token 统计。

## read_chat_tool_call（抓取全文）

参数：`session`（必填）、`tool_call_id`（必填，来自预览）、`char_offset`（默认 0，续读用）。

输出样式：

```
Session: chat_2026-12-27_14-30-36.res | tool call: write_file | id=call_abc123 | at message #1

=== ARGUMENTS ===
path: res://scripts/player.gd
content:
<<<
extends CharacterBody2D
func _ready() -> void:
	pass
>>>

=== RESULT (#2 tool write_file) ===
File written: res://scripts/player.gd (1234 bytes)
```

要点：

- `=== ARGUMENTS ===` 是模型当时的工具入参，已展开为「键: 值」；单行字符串直接跟在冒号后，多行字符串用 `<<<` 与 `>>>` 包裹并保留真实换行（`edit_file` 的 `old_string` / `new_string` 可直接阅读）；非字符串值按 JSON 输出；`arguments` 不是合法 JSON 时原样输出并注明。
- `=== RESULT ===` 是对应的工具回执原文；找不到回执时写明 `(no matching tool result message — the call may have been interrupted before finishing)`。
- 不做内容裁剪，只受单次输出预算限制；超出时分页返回（见下一节）。

## `[PARTIAL]` 与续读

- `read_chat_session`：`[PARTIAL] Showing messages #a-#b of N … Continue: start_index=<下一个要读的索引>`，下次把 `start_index` 传回去。
- `read_chat_tool_call`：`[PARTIAL] chars 0-19999 of 63521. Continue: char_offset=20000`，下次把 `char_offset` 传回去。
- 看到 `[PARTIAL]` 就说明结果不是全量，不要据此下「只有这些」的结论。

## 推荐检索流程

1. `list_folder("res://addons/godot_ai_chat/chat_sessions")`
2. 按任务线索（时间 / 关键词）挑 1~3 个候选，`read_chat_session` 预览（长会话按 `start_index` 续读）
3. 需要精确定位改动：`search_chat_sessions(query)` 找到命中的消息索引
4. 从预览里取 `id=call_...`，`read_chat_tool_call(session, tool_call_id)` 取全文
5. `report_task_result` 汇报，标注来源：会话文件名 + 消息索引 + tool_call_id

## 常见误区

- 用 `read_file` 直接读 `.res`：二进制存档，直接读会整份输出（含图片字节），浪费上下文；请用上面三个工具。
- 把预览当精确内容：预览正文有上限，工具入参和回执被剔除；引用改动必须走 `read_chat_tool_call`。
- 只看第一个命中就下结论：命中可能分散在多个会话，必要时多预览几份。
- 任务说「当前对话」时：当前会话文件名由 Main Agent 的系统提示词给出，检索「以前」的内容时注意排除它。
