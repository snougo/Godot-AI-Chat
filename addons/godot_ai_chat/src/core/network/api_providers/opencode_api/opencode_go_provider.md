# OpenCode Go Provider 接入说明

> 适用脚本：`opencode_go_provider.gd`
> 最后更新：2026-12-17

本文件记录 OpenCode Go 接入的实现约定、维护方法，以及一个已调研但尚未接入的端点（Gemini Interactions API）的备忘。

---

## 1. 概述

OpenCode Go 按「协议族」把模型分到不同端点，全部挂在 inference 根之下：

```
https://opencode.ai/inference/go
├── /v1/models                     模型列表（含路由元数据）
├── /openai/v1/chat/completions    OpenAI Chat Completions 族
├── /openai/v1/responses           OpenAI Responses 族
├── /openai/v1/embeddings          Embeddings（非对话）
├── /anthropic/v1/messages         Anthropic Messages 族
├── /google/v1beta/models/{id}:generateContent
└── /systemone/v1/systemone        Decision 模型（非对话）
```

> 补充（2026-12-17 复核官方 Inference API 文档）：Go 另提供 Responses WebSocket 长连接（`wss://opencode.ai/inference/go/openai/v1/responses`）与 OpenAI Decisions 格式（官方文档为 `/inference/openai/v1/decisions`，同为 decision 模型，Go 侧路径未实测）；前者为可选传输、后者非对话，本插件均未使用。官方 `/inference` 根下的音频端点（transcriptions / speech）在 Go 目录中无对应模型，故未列入。

本 Provider 对外是一个单一 Provider，内部持有四个协议 Handler，按模型自动路由。

---

## 2. 协议族与端点映射

模型使用哪个协议，由 `/v1/models` 响应里的元数据决定，**不由代码里的模型名单决定**：

```json
{
  "id": "claude-haiku-5-5",
  "recommended_api": "messages",
  "api": {
    "messages": { "base_url": "https://opencode.ai/inference/go/anthropic/v1", ... }
  }
}
```

协议键 → 族段的映射（`PROTOCOL_FAMILY`）：

| 协议键 | 族段 | 对话可用 | 说明 |
|---|---|---|---|
| `chat-completions` | `openai` | ✅ | 默认协议，多数模型 |
| `responses` | `openai` | ✅ | GPT / Grok / Muse Spark 系 |
| `messages` | `anthropic` | ✅ | Claude / Qwen / MiniMax 系 |
| `generate-content` | `google` | ✅ | Gemini 原生 |
| `interactions` | `google` | ❌ | Gemini 新协议，未接入，见 §7 |
| `systemone` | `systemone` | ❌ | Decision 模型（`type=decision`） |
| `embeddings` | `openai` | ❌ | `type=embedding` |

`SUPPORTED_PROTOCOLS` 只列已适配的四种。`_pick_protocol()` 的策略是：优先 `recommended_api`，但必须落在 `SUPPORTED_PROTOCOLS` 内；否则按优先级回退到 `api` 对象里存在的其他已适配协议。这就是 `gemini-4-argon`（`recommended_api=interactions`）自动走 `generate-content` 的原因。

---

## 3. 路由机制

### 3.1 两级解析（`_resolve_route`）

1. **运行时路由表**（`static var _route_table`）：由 `parse_model_list_response()` 从 `/v1/models` 填充。
2. **默认 Chat Completions**：路由表里没有该模型时走这条，并通过 `GAC_AIChatLogger.warn` 提示一次。

> **没有任何硬编码兜底表**：既没有静态模型列表，也没有「模型 → 协议」的猜测表。
> 列表解析失败时由 `network_manager` 走 `failed` 分支显式报错；条目缺少 `api` 字段时显式回退 chat 并警告。
> 理由：无数据时的猜测既可能过期，又会掩盖「元数据缺失」这个真实异常。

### 3.2 为什么路由表是 static

`GAC_ProviderFactory` 每次操作都 `new()` 一个新实例，模型列表解析与随后的对话请求落在**不同实例**上。实例级路由表会在两者之间丢失。

### 3.3 为什么删除了所有兜底表

历史教训：旧实现维护了 4 个协议数组（22 条），其中 4 条已失效（`longcat-2.0`、`step-5-preview`、`minimax-m2.7`、`minimax-m2.5`），另有 3 条未收录导致路由错误（`gpt-5.6-luna`、`qwen3.7-plus`、`qwen4-max`）。

后来的折中方案是「chat 默认 + 非 chat 例外表」（`FALLBACK_NON_CHAT_ROUTE`），但它仍有三个问题：

1. 唯一生效场景是「用户在中转站上再套一层中转」，与 opencode go 自身的定位冲突；
2. 它仍是无数据时的猜测，性质与静态模型列表相同；
3. **最严重**：命中兜底表时不报警告，掩盖了「条目缺少 `api` 字段」这一真实异常。

因此全部移除。现在的规则只有一条：有元数据按元数据，没有就默认 chat 并警告。

---

## 4. Base URL 语义

配置里填的是 **inference 根**（默认 `https://opencode.ai/inference/go`），不含族段与版本段。

- 族段由 `get_request_url()` 按路由结果补齐；
- 版本段（`v1` / `v1beta`）与端点名由各 Handler 自行补齐。

因此**绝不能**把 `/v1/models` 返回的完整 `base_url` 直接交给 Handler——会拼出 `/v1/v1/`。`_family_from_base_url()` 只从官方 URL 中提取 `/inference/go/` 之后的第一段作为族段，这样用户配置的代理地址仍然生效。

`_normalize_base_url()` 会把误粘的族段与版本段截回 inference 根。

---

## 5. 请求头约定

| 头 | 要求 |
|---|---|
| `x-opencode-session` | **必须**，同一对话保持稳定值，不同对话不同。缺失返回 400 `MissingSessionID` |
| `User-Agent` | **必须**自定义（`GodotAIChat/1.5.0 (Godot Editor Plugin)`），不能用通用 HTTP 库名 |
| 鉴权 | Chat / Responses / Google 用各自协议头；`/anthropic/v1/messages` **只接受 `x-api-key`**，Bearer 会返回 401 |

Session ID 由 `GAC_BaseLLMProvider` 的静态字段承载，由 `SessionManager` 在会话新建/加载时绑定。

---

## 6. 模型视觉能力

`GAC_ModelCapabilityTable` 是一张**视觉能力白名单**：

- 只有 `supports_image = true` 的条目的模型才会保留图片；
- 未登记 / 登记为 `false` 的模型一律剥离图片（避免把图片发给未确认支持的模型导致网关挂起）；
- 三态查询 `query_image_capability()` 区分「明确不支持」与「未登记」，警告文案不同，可执行动作也不同（改现有条目 vs 新增条目）。

判定链：`_sanitize_messages()` → `query_image_capability()`，一次查询同时决定「是否剥离」与「用哪条警告文案」。

`.tres` 随插件版本分发，代码中不内置任何模型能力知识。

---

## 7. 未接入：Gemini Interactions API

### 7.1 现状

- Google 侧：Interactions 是 2026-06 GA 的新接口，`generateContent` 转为 legacy 但**仍完全支持**。
- opencode 文档：endpoint 表**只有** `models/{id}:generateContent`，未列 `interactions`。
- models.dev 注释：`Go exposes /inference/go/google/v1beta/interactions … verified on Zen 2026-11-20; **not re-verified on Go (probe key expired)**`。
- 上游状态：aimock 标注该 API 仍是 **beta**，事件类型与请求结构可能变化；2026-05-20 已有过一次破坏性变更（`outputs[]` → `steps[]`）。
- 2026-12-17 复核：`models.dev` 的 `providers/opencode-go/models/gemini-4-argon.toml` 中 `recommended_api` 仍为 `interactions`，`[api.generate-content]` 与 `[api.interactions]` 两条 api 均在列（同一 `base_url`）；Go 上仍未复验（probe key expired）。官方 Model API 文档的协议键列举未包含 `interactions`（也未列 `systemone`），该协议键目前只见于 models.dev 元数据。

结论：新端点存在但未文档化、Go 上未复验、上游未稳定。**旧端点实测可用，故暂不切换。**

### 7.2 与 `generate-content` 的契约差异（7 项）

| 契约 | generateContent（现实现） | interactions |
|---|---|---|
| 端点 | `models/{id}:streamGenerateContent?alt=sse` | `POST google/v1beta/interactions` |
| 请求体 | `contents[].parts[]` | `input`（string / Content[] / Step[]） |
| 系统指令 | `systemInstruction.parts[].text` | `system_instruction`（纯字符串） |
| 工具定义 | `tools[].functionDeclarations[]`（顶展 schema） | `tools[{type:"function", name, description, parameters}]` |
| 工具结果 | `functionResponse` part，按 name + 顺序对齐 | `function_result` step，**必须带 `call_id`** 对应 `function_call.id` |
| 流式 | JSON 数组 / `candidates[].content.parts[]` | typed SSE 事件 |
| 多轮 | 全量回传 contents | `previous_interaction_id` 有状态链，或回放全部 Step[]（含 thought signature） |

**最大的实现障碍**：`GAC_GeminiProvider` 目前依赖「functionCall 不带 ID，按名称 + 顺序对齐」的假设（见该文件第 18 行注释）。interactions 的 `function_result` 要求 `call_id` 严格对应 `function_call.id`，接入时必须把 id 从流式解析一路贯穿到 `GAC_ChatMessage.tool_call_id`，否则工具调用链全部失效。

### 7.3 SSE 事件格式（beta）

```
data: {"event_type":"interaction.start","interaction":{"id":"...","status":"in_progress"}}
data: {"event_type":"content.start","index":0,"content":{"type":"text"}}
data: {"event_type":"content.delta","index":0,"delta":{"type":"text","text":"Hi "}}
data: {"event_type":"content.stop","index":0}
data: {"event_type":"interaction.complete","interaction":{"id":"...","status":"completed","usage":{...}}}
```

工具调用 delta：`{"type":"function_call","id":"tc_abc123","name":"get_weather","arguments":{...}}`

注意：不同来源对 `input` 的写法互相矛盾（`Step[]` 的 `{type:"user_input", content:[...]}` vs `Turn[]` 的 `{role:"user", parts:[...]}`），beta 期以实测为准。

### 7.4 接入前的验证命令

```bash
curl -sS -X POST "https://opencode.ai/inference/go/google/v1beta/interactions" \
  -H "Authorization: Bearer $OPENCODE_API_KEY" \
  -H "Content-Type: application/json" \
  -H "x-opencode-session: probe-$(date +%s)" \
  -H "User-Agent: GodotAIChat/1.5.0" \
  -d '{"model":"gemini-4-argon","input":"Say hi","stream":false}'
```

结果判读：

| 结果 | 含义 | 动作 |
|---|---|---|
| 200 | Go 侧已开放 | 可开始接入 |
| 401 / 403 | 鉴权头不对（试 `x-api-key` 或 `x-goog-api-key`） | 换头重试 |
| 404 / `unsupported` | Go 尚未开放 | 继续等待 |

### 7.5 重启接入的三个信号

1. 上述 curl 返回 200；
2. opencode 文档的 endpoint 表出现 `interactions` 一行；
3. `models.dev` 的 `gemini-4-argon.toml` 删掉 `generate-content` 分支（硬性下架信号，届时必须改）。

---

## 8. 维护清单

模型上下线时（建议每个季度，或收到 404 后立即执行）：

1. 拉取最新列表，检查协议与基址：
   ```bash
   curl -s https://opencode.ai/inference/go/v1/models \
     | jq -r '.data[] | [.id, .recommended_api, .api[.recommended_api].base_url] | @tsv'
   ```
2. 若有新协议键（如 `interactions` 之外的新值），核对 `PROTOCOL_FAMILY` 与 `SUPPORTED_PROTOCOLS`；
3. 若有新增的 `recommended_api` 值，确认 `_pick_protocol` 的回退是否仍然合理；
4. 若用到新的视觉模型，补进 `model_capability_table.tres`（`supports_image = true`）；
5. 若某模型已下线，从能力表中移除对应条目。

离线核对可查 `anomalyco/models.dev` 仓库的 `providers/opencode-go/models/` 目录（2026-12-17 时为 58 个模型文件，含 free / deprecated / decision / embedding 条目；实时列表会过滤非 chat 与免费模型）。

**不需要**维护「模型 → 协议」的完整名单——那是 `/v1/models` 的职责。

---

## 9. 变更记录

| 日期 | 内容 |
|---|---|
| 2026-12-03 | 路由由硬编码数组改为 `/v1/models` 元数据驱动；新增协议回退策略（`interactions` → `generate-content`）；过滤 `type != chat` 与 `-free` 模型 |
| 2026-12-03 | 移除静态模型列表与 `FALLBACK_NON_CHAT_ROUTE`：无元数据时显式回退 chat 并警告，不再做任何协议猜测 |
| 2026-12-03 | `GAC_ModelCapabilityTable` 由「纯文本黑名单 + 默认放行」改为「视觉白名单 + 未登记即纯文本」，并引入三态警告 |
| 2026-12-03 | 移除死枚举 `StreamParserType.LOCAL_SSE`（历史遗留的本地推理分支） |
| 2026-12-17 | 复核 OpenCode Go API：文本推理端点、Base URL、请求头约定均无破坏性变化；抽查 kimi-k3.1-pro / qwen3.8-flash / minimax-m4 / glm-5.4 / hy4 / muse-ember-1.1 / subq-savant-1.4-free / beam-contributor / deepseek-v4.1-flash-fast / space-bunny，协议键均在 `PROTOCOL_FAMILY` 已覆盖范围内，无新增协议键 |
| 2026-12-17 | 复核 Gemini Interactions 状态：`gemini-4-argon` 元数据仍推荐 `interactions` 且保留 `generate-content`，Go 上未复验，§7 结论不变；官方新增的 Responses WebSocket、OpenAI Decisions 等端点已补记于 §1 |
