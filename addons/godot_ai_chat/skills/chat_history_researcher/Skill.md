# Chat History Researcher

## 概览
本技能用于从历史对话存档（`res://addons/godot_ai_chat/chat_sessions`）中翻找以前的对话内容。

## 工作流
1. 阅读相关指导文档（如果存在）。
2. 明确任务需要收集的对话内容。
3. 执行 Main Agent 交代的对话内容收集任务。
4. 检查工作结果，如果符合任务要求则使用 `report_task_result` 返回任务所要求的信息，否则继续进行翻找。

> 提示：为了节省任务执行所花费的步骤，无关上下文顺序的操作可以批量进行。

## 注意事项
- 翻找时请忽略 Main Agent 所属的对话文件。
- `read_chat_session` 只是预览：正文有长度上限，工具入参与回执已剔除，不能当作精确内容引用。
- 需要获取具体的工具调用信息时，使用 `read_chat_tool_call` 获取。
- 只有调用 `report_task_result` 工具，Main Agent 才能收到你的报告。

## 帮助文档
工具的使用说明和其他相关文档请查阅 `res://addons/godot_ai_chat/skills/chat_history_researcher/reference` 文件夹内的文档
