@tool
extends GAC_ChatView

# 当前聊天窗口逻辑控制器
#
# 作为纯视图层，订阅 GAC_ChatSession 的数据变更信号进行渲染，
# 并负责流式渲染、可视性剔除与自动滚动。
#
# 职责边界：
# 1. 数据的增删一律由 GAC_ChatSession 负责，本类不得直接改写其内容；
# 2. 协议解析由 Provider 负责，本类只消费协议无关的 GAC_LLMStreamDelta；
# 3. 数据落地由 StreamMessageAssembler 负责，本类只驱动 UI 动画。


# --- Signals ---

# 当 Token 使用量更新时发出
signal token_usage_updated(usage: Dictionary)


# --- Constants ---

const ChatMessageBlock = preload("res://addons/godot_ai_chat/src/core/ui/chat_message_block.gd")
const StreamMessageAssembler := preload("res://addons/godot_ai_chat/src/core/stream_message_assembler.gd")

const CULLING_INTERVAL: float = 0.2 # 每秒检测5次，足够平滑且低耗
# 消息块场景
const CHAT_MESSAGE_BLOCK_SCENE: PackedScene = preload(GAC_PluginPaths.CHAT_MESSAGE_BLOCK_SCENE)
# [自动滚动] 距底部多少像素以内视为"在底部"
# [不要调大] 该容差直接决定"用户滚走一格滚轮后会不会被拽回去"：
# 容差过大时，用户只滚一格仍被判为在底部，下一次内容增长就会被重新拉到底。
const BOTTOM_THRESHOLD: float = 16.0
# 可视性剔除缓冲区（像素）：上下各预留，确保快速滚动时不会看到空白
const CULLING_BUFFER: float = 400.0
# 剔除调试输出的可见块数量阈值（低于该值不打印，避免刷屏）
const CULLING_DEBUG_THRESHOLD: int = 16


# --- Public Vars ---

# 消息列表容器引用
var chat_list_container: VBoxContainer
# 滚动容器引用
var chat_scroll_container: ScrollContainer
# 当前加载的聊天历史资源（唯一数据源）
var session: GAC_ChatSession
# 当前使用的模型名称（用于助手消息标题展示）
var current_model_name: String = ""


# --- Private Vars ---

var _culling_timer: float = 0.0
var _is_loading: bool = false
# 重绘期间又被请求重绘时置位，待当前重绘结束后补做一次
var _refresh_pending: bool = false

# [自动滚动] 用户是否在底部，允许自动跟随
var _auto_scroll_enabled: bool = true
# [自动滚动] 防递归标志，区分程序滚动和用户操作
var _is_auto_scrolling: bool = false
# [自动滚动] 用于检测是否信号已经连接
var _scroll_signals_connected: bool = false

# 流式装配器：持有正在构建的助手消息，消费 Provider 产出的 GAC_LLMStreamDelta
var _assembler: StreamMessageAssembler = StreamMessageAssembler.new()
# 正在渲染的流式消息块
var _streaming_block: ChatMessageBlock = null
# 流式已渲染、待正式绑定的消息 instance_id 集合（用于跳过 message_added 的重复渲染）
var _stream_rendered_ids: Dictionary = {}


# --- Built-in Functions ---

func _process(delta: float) -> void:
	# 被编辑的场景实例不跑剔除/滚动逻辑（引用未注入时虽会早退，这里显式挡掉更清楚）
	if GAC_ToolBox.is_in_edited_scene(self):
		return
	
	if not _scroll_signals_connected:
		_ensure_scroll_signal_connected()
	
	_culling_timer += delta
	if _culling_timer >= CULLING_INTERVAL:
		_culling_timer = 0.0
		_update_visibility_culling()


# --- Public Functions ---

func get_session() -> GAC_ChatSession:
	return session


# 加载聊天会话并刷新显示
func load_session(p_session: GAC_ChatSession) -> void:
	_unbind_history()
	
	session = p_session
	
	if session != null:
		session.message_added.connect(_on_history_message_added)
		session.turn_rolled_back.connect(refresh_display)
	
	# 清理流式临时状态
	discard_streaming_message()
	refresh_display()


# 清空当前会话视图（仅断开数据绑定并清空 UI，不删除数据）
func clear_session() -> void:
	_unbind_history()
	
	session = null
	discard_streaming_message()
	
	for child: Node in chat_list_container.get_children():
		child.queue_free()


# 追加用户消息到历史（渲染由数据信号驱动）
func append_user_message(p_text: String, p_images: Array = []) -> void:
	session.add_user_message(p_text, p_images)


# 追加错误消息到 UI（不入库）
func append_error_message(p_text: String) -> void:
	var block: ChatMessageBlock = _create_block()
	block.set_error(p_text)
	_scroll_to_bottom()


# 追加工具消息到历史（渲染由数据信号驱动）
func append_tool_message(p_tool_name: String, p_result_text: String, p_tool_call_id: String, p_image_data: PackedByteArray = PackedByteArray(), p_image_mime: String = "") -> void:
	var msg: GAC_ChatMessage = GAC_ChatMessage.new(GAC_ChatMessage.ROLE_TOOL, p_result_text, p_tool_name)
	msg.tool_call_id = p_tool_call_id
	
	if not p_image_data.is_empty():
		msg.add_image(p_image_data, p_image_mime)
	
	session.add_message(msg)


# 处理单个协议无关流式增量
# [param p_delta]: 已由 StreamRequest 主线程入口通过 Provider 解析出的增量
func handle_stream_delta(p_delta: GAC_LLMStreamDelta) -> void:
	if p_delta == null:
		return
	
	# 1. 确保存在正在渲染的流式块（全量重绘可能已释放旧块）
	_ensure_streaming_block()
	
	# 2. 增量 → 数据（装配器侧）
	_assembler.apply(p_delta)
	
	# 3. 增量 → UI 动画
	if not p_delta.content_delta.is_empty():
		_streaming_block.append_chunk(p_delta.content_delta)
	
	if not p_delta.reasoning_delta.is_empty():
		_streaming_block.append_reasoning(p_delta.reasoning_delta)
	
	# 4. 工具调用视觉反馈
	if not p_delta.tool_call_deltas.is_empty():
		var streaming_msg: GAC_ChatMessage = _assembler.get_message()
		if streaming_msg != null:
			for tc: Dictionary in streaming_msg.tool_calls:
				_streaming_block.show_tool_call(tc)
	
	# 5. Token 统计
	if not p_delta.usage.is_empty():
		update_token_usage(p_delta.usage)


# 处理单个原始流式数据块（向后兼容包装）
func handle_stream_chunk(p_raw_chunk: Dictionary, p_provider: GAC_BaseLLMProvider) -> void:
	if p_provider == null:
		return
	handle_stream_delta(p_provider.parse_stream_chunk(p_raw_chunk))


# 结束流式接收：刷出缓冲并将流式消息入库
func flush_stream_buffer() -> void:
	var has_live_block: bool = is_instance_valid(_streaming_block)
	
	if has_live_block:
		_streaming_block.finish_stream()
	
	var finished_msg: GAC_ChatMessage = _assembler.take()
	
	if finished_msg != null and session != null:
		# 记录生成时的模型名：历史消息重绘时必须用它，而非实时的 current_model_name
		if not current_model_name.is_empty():
			finished_msg.metadata[GAC_ChatMessage.META_MODEL_NAME] = current_model_name
		
		# 仅当该消息确实被流式块实时渲染过，才标记跳过 message_added 的重复渲染。
		# 若流式块因重绘被释放且此后再无 chunk 触发重建，则必须让 message_added
		# 正常渲染，否则消息会入库成功却从 UI 上消失。
		if has_live_block:
			_stream_rendered_ids[finished_msg.get_instance_id()] = true
		
		session.add_message(finished_msg)
	elif has_live_block:
		# 空响应：移除空 block
		_streaming_block.queue_free()
	
	_streaming_block = null


# 丢弃正在接收中的流式消息（用于用户主动点击 Stop）
# 既不落库，也不保留 UI 块。数据层面的回滚由 GAC_ChatSession.rollback_incomplete_turn() 负责。
func discard_streaming_message() -> void:
	_assembler.begin()
	
	if is_instance_valid(_streaming_block):
		_streaming_block.queue_free()
	_streaming_block = null
	
	_stream_rendered_ids.clear()


# 剥离正在接收中的流式消息（用于请求超时或网络异常中断）
# 保留 UI 上已渲染出的半截内容供用户查看（若完全为空则移除空块），但清空装配器、绝不写入 GAC_ChatSession，
# 避免半截残缺回复被持久化到存档并在下一轮请求中作为正式回答回传给 API。
func detach_streaming_message() -> void:
	var has_partial_content: bool = _assembler.has_content()
	_assembler.begin()
	
	if is_instance_valid(_streaming_block):
		if has_partial_content:
			_streaming_block.finish_stream()
		else:
			_streaming_block.queue_free()
	
	_streaming_block = null
	_stream_rendered_ids.clear()


# 全量重绘消息列表
# 供外部在「流式数据被修正」或「数据层发生回滚」后调用；重绘期间重复调用会被合并。
func refresh_display() -> void:
	if _is_loading:
		_refresh_pending = true
		return
	
	_is_loading = true
	
	for child: Node in chat_list_container.get_children():
		child.queue_free()
	
	# 重绘释放了包括流式块在内的全部子节点，必须同步清空引用与待绑定标记：
	# 否则后续 handle_stream_chunk() 会对已释放节点调用 append_chunk()
	# （流式块本身会在下一个数据块到来时由 _ensure_streaming_block() 重建）
	_streaming_block = null
	_stream_rendered_ids.clear()
	
	await get_tree().process_frame
	
	if session != null:
		for msg: GAC_ChatMessage in session.messages:
			if msg.role == GAC_ChatMessage.ROLE_SYSTEM:
				continue
			_render_message(msg)
			await get_tree().process_frame
	
	_is_loading = false
	await get_tree().process_frame
	await get_tree().process_frame
	_scroll_to_bottom()
	_update_visibility_culling()
	
	if _refresh_pending:
		_refresh_pending = false
		refresh_display()


# 仅重绘「最后一条消息」对应的 UI 块
# [使用场景] 助手消息的正文被事后修正（如伪工具调用被抢救回 content）后刷新显示。
# [为什么不复用 refresh_display()] 全量重绘会清空列表、然后一帧一条地重建整个列表，
#   长对话下用户会看到消息从顶部逐条回放（观感上像"对话被重载"）；
#   本方法只替换末尾一个块，其余块与滚动位置完全不动。
func refresh_last_message_block() -> void:
	if _is_loading or session == null:
		return
	
	# 找到最后一条会被渲染的消息（与 refresh_display 一样跳过 SYSTEM 消息）
	var last_msg: GAC_ChatMessage = null
	for i: int in range(session.messages.size() - 1, -1, -1):
		if session.messages[i].role != GAC_ChatMessage.ROLE_SYSTEM:
			last_msg = session.messages[i]
			break
	if last_msg == null:
		return
	
	# 没有可替换的末尾块：退回全量重绘兜底
	if chat_list_container.get_child_count() == 0:
		refresh_display()
		return
	
	var last_block: Node = chat_list_container.get_child(chat_list_container.get_child_count() - 1)
	chat_list_container.remove_child(last_block)
	last_block.queue_free()
	
	# 末尾块若正好是流式块，引用一并作废（下次有 chunk 时由 _ensure_streaming_block 重建）
	if last_block == _streaming_block:
		_streaming_block = null
	
	_render_message(last_msg)
	_follow_to_bottom_if_enabled()


# 更新 Token 使用量并发出信号
func update_token_usage(p_usage: Dictionary) -> void:
	if not p_usage.is_empty():
		token_usage_updated.emit(p_usage)


# --- Private Functions ---

# 断开当前历史的数据信号绑定
func _unbind_history() -> void:
	if session == null:
		return
	if session.message_added.is_connected(_on_history_message_added):
		session.message_added.disconnect(_on_history_message_added)
	if session.turn_rolled_back.is_connected(refresh_display):
		session.turn_rolled_back.disconnect(refresh_display)


# 数据信号回调：渲染新追加的消息
func _on_history_message_added(p_msg: GAC_ChatMessage) -> void:
	var msg_id: int = p_msg.get_instance_id()
	if _stream_rendered_ids.has(msg_id):
		_stream_rendered_ids.erase(msg_id)
		return
	
	# 全量分帧重绘进行中时，禁止单条消息插队渲染：
	# refresh_display() 会遍历 session.messages，此时新消息本来就会被渲染到，
	# 这里若再渲染一次，会造成同一条消息在 UI 中出现两次且顺序错乱。
	# 置位 _refresh_pending 交由当前重绘收尾时统一补刷。
	if _is_loading:
		_refresh_pending = true
		return
	
	_render_message(p_msg)
	# 用户自己发出的消息必须让他看到；其余来源（工具结果、助手回复等）
	# 只在用户本就停在底部时才跟随，避免打断向上翻阅历史
	if p_msg.role == GAC_ChatMessage.ROLE_USER:
		_scroll_to_bottom()
	else:
		_follow_to_bottom_if_enabled()


# 渲染单条消息为 UI block
func _render_message(p_msg: GAC_ChatMessage) -> void:
	var model_name: String = ""
	if p_msg.role == GAC_ChatMessage.ROLE_ASSISTANT:
		model_name = String(p_msg.metadata.get(GAC_ChatMessage.META_MODEL_NAME, ""))
		# 兼容旧存档：无记录时回退到当前模型名
		if model_name.is_empty():
			model_name = current_model_name
	
	_add_block(p_msg.role, p_msg.content, p_msg.tool_calls, p_msg.images, p_msg.reasoning_content, model_name)


# 执行可视性剔除逻辑
func _update_visibility_culling() -> void:
	if _is_loading:
		return
	if not is_instance_valid(chat_scroll_container) or not is_instance_valid(chat_list_container):
		return
	
	# [安全检查] 如果容器高度为 0，说明布局还没准备好，跳过本次计算
	# 否则所有节点的 position 都是 0，会导致全部 resume
	if chat_list_container.size.y <= 1.0:
		return
	
	# 1. 获取视口范围
	# scroll_vertical 代表可视区域顶部的偏移量
	var scroll_offset: float = chat_scroll_container.scroll_vertical
	var viewport_height: float = chat_scroll_container.size.y
	
	# 2. 设置缓冲区 (Buffer)
	var visible_top: float = scroll_offset - CULLING_BUFFER
	var visible_bottom: float = scroll_offset + viewport_height + CULLING_BUFFER
	
	# --- Debug 统计变量 ---
	var total_count: int = 0
	var suspended_count: int = 0
	var visible_count: int = 0
	# --------------------
	
	# 3. 遍历并切换状态
	for child: Node in chat_list_container.get_children():
		if child is ChatMessageBlock:
			var block: ChatMessageBlock = child
			total_count += 1 # 统计总数
			# VBoxContainer 中，子节点的 position.y 是相对于容器顶部的偏移
			var child_top: float = block.position.y
			var child_bottom: float = child_top + block.size.y
			
			# 判断是否与扩充后的视口相交
			# 如果 (子节点底部 < 视口顶部) 或 (子节点顶部 > 视口底部)，则完全在视口外
			if child_bottom < visible_top or child_top > visible_bottom:
				block.suspend_content()
				suspended_count += 1 # 统计挂起数
			else:
				block.resume_content()
				visible_count += 1 # 统计可见数
	
	# --- 打印 Debug 信息 ---
	# 只有当可见消息块较多时才打印，避免刷屏
	if visible_count > CULLING_DEBUG_THRESHOLD:
		GAC_Logger.debug("Debug: Total: %d | Visible: %d | Suspended: %d" % [total_count, visible_count, suspended_count])
	
	# [调试] 如果卡死依然发生，请观察控制台输出
	# 正常情况下，151个消息块，suspended_count 应该在 140 以上
	#print("Culling: Suspended %d / %d" % [suspended_count, chat_list_container.get_child_count()])


# 添加一个消息块到 UI
func _add_block(p_role: String, p_content: String, p_tool_calls: Array = [], p_images: Array = [], p_reasoning: String = "", p_model_name: String = "") -> void:
	var block: ChatMessageBlock = _create_block()
	block.set_content(p_role, p_content, p_model_name, p_tool_calls, p_reasoning)
	
	for img: Dictionary in p_images:
		if img.has("data"):
			block.display_image(img.data, img.get("mime", "image/png"))


# 实例化一个新的消息块
func _create_block() -> ChatMessageBlock:
	var block: ChatMessageBlock = CHAT_MESSAGE_BLOCK_SCENE.instantiate(PackedScene.GEN_EDIT_STATE_DISABLED)
	chat_list_container.add_child(block)
	return block


# 确保存在正在渲染的流式块；不存在则新建，并把装配器已累积的内容补渲染回去
# [为什么需要补渲染] refresh_display() 会释放包括流式块在内的全部子节点。
# 若重绘发生在流式进行中，新块必须从装配器的当前状态重建，
# 否则后续只会显示增量文本的尾部，与最终入库的完整消息不一致。
func _ensure_streaming_block() -> void:
	if is_instance_valid(_streaming_block):
		return
	
	_streaming_block = _create_block()
	_streaming_block.start_stream(GAC_ChatMessage.ROLE_ASSISTANT, current_model_name)
	
	var partial: GAC_ChatMessage = _assembler.get_message()
	if partial != null:
		if not partial.content.is_empty():
			_streaming_block.append_chunk(partial.content)
		if not partial.reasoning_content.is_empty():
			_streaming_block.append_reasoning(partial.reasoning_content)
		for tc: Dictionary in partial.tool_calls:
			_streaming_block.show_tool_call(tc)
	
	_follow_to_bottom_if_enabled()


# 强制滚动到列表底部
# [使用场景] 仅限"必须让用户看到最新内容"的场合：加载/重绘会话、用户自己发出消息、
# 错误提示。常规消息渲染必须走 _follow_to_bottom_if_enabled()，
# 否则会夺走用户正在查看的历史位置。
func _scroll_to_bottom() -> void:
	_auto_scroll_enabled = true
	await get_tree().process_frame
	await get_tree().process_frame
	_apply_auto_scroll()


# 仅在用户本就处于底部时才跟随到底部
# [为什么 await 之后再判一次] 等待布局的这两帧里用户可能已经滚走，
# 必须以那一刻的意图为准，否则会把用户刚滚出的位置拽回去。
func _follow_to_bottom_if_enabled() -> void:
	if not _auto_scroll_enabled:
		return
	
	await get_tree().process_frame
	await get_tree().process_frame
	
	if not _auto_scroll_enabled:
		return
	
	_apply_auto_scroll()


# 判断给定滚动值是否已贴近底部
# [容差用途] 布局更新与滚动值更新存在一帧错位，严格要求等于底部会导致判定抖动。
# 内容不足一屏时恒为 true，避免用户"无法停在非底部"。
func _is_near_bottom(p_value: float) -> bool:
	if not is_instance_valid(chat_scroll_container):
		return true
	
	var sb: ScrollBar = chat_scroll_container.get_v_scroll_bar()
	if sb == null:
		return true
	
	var max_scroll: float = sb.max_value - sb.page
	return p_value >= max_scroll - BOTTOM_THRESHOLD


# 即时滚动到底部（layout 更新后执行）
func _apply_auto_scroll() -> void:
	if not is_instance_valid(chat_scroll_container):
		return
	
	var sb: ScrollBar = chat_scroll_container.get_v_scroll_bar()
	if sb:
		chat_scroll_container.scroll_vertical = sb.max_value


# 确保 ScrollBar 的信号已连接（延迟连接，因为 ScrollBar 可能在节点初始化时尚未创建）
func _ensure_scroll_signal_connected() -> void:
	if not is_instance_valid(chat_scroll_container):
		return
	
	var sb: ScrollBar = chat_scroll_container.get_v_scroll_bar()
	if not sb:
		return
	
	if not sb.changed.is_connected(_on_scroll_bar_changed):
		sb.changed.connect(_on_scroll_bar_changed)
	if not sb.value_changed.is_connected(_on_scroll_value_changed):
		sb.value_changed.connect(_on_scroll_value_changed)
	
	_scroll_signals_connected = true


# --- Signal Callbacks ---

# ScrollBar 属性变化时触发（max_value 增加等），自动跟随到底部
func _on_scroll_bar_changed() -> void:
	if _is_auto_scrolling or not _auto_scroll_enabled:
		return
	
	_is_auto_scrolling = true
	_apply_auto_scroll()
	_is_auto_scrolling = false


# ScrollBar 值变化时触发（用户手动滚动），更新自动跟随的意图
func _on_scroll_value_changed(p_value: float) -> void:
	if _is_auto_scrolling:
		return  # 程序触发的，忽略
	
	_auto_scroll_enabled = _is_near_bottom(p_value)
