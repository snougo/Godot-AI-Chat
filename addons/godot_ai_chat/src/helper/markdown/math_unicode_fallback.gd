extends RefCounted

# LaTeX 数学公式 → Unicode 纯文本的降级转换器（方案 A）
#
# 纯文本处理，无网络、无 UI 依赖。
# Godot 的 RichTextLabel 不具备数学排版能力，本转换器把常见 LaTeX 子集转成
# 可读的 Unicode 文本：希腊字母、运算符/关系符/箭头/大型运算符/函数名直接映射；
# 上下标优先用 Unicode 上下标字符，无法映射时退化为 ^(…) / _(…)；
# \frac 输出 a/b，\sqrt 输出 √(x)，矩阵按空格分列、换行分行。
# 未知命令去掉反斜杠保留命令名；反斜杠转义还原为字面量。


# --- Inner Classes ---

# 解析状态（静态函数间共享的可变游标）
class _ParserState:
	var src: String = ""
	var pos: int = 0
	var depth: int = 0


# --- Constants ---

# 递归解析深度上限（防御病态输入）
const MAX_DEPTH: int = 32
# 输出字符数上限（超出截断，避免超长公式拖慢排版）
const MAX_OUTPUT_LENGTH: int = 4000

# 命令名 → Unicode 符号
const SYMBOLS: Dictionary = {
	# 希腊字母（小写）
	"alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ε",
	"varepsilon": "ε", "zeta": "ζ", "eta": "η", "theta": "θ", "vartheta": "ϑ",
	"iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ",
	"omicron": "ο", "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ",
	"sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ", "phi": "φ",
	"varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
	# 希腊字母（大写）
	"Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ",
	"Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ",
	"Omega": "Ω",
	# 运算符
	"times": "×", "div": "÷", "pm": "±", "mp": "∓", "cdot": "⋅", "ast": "∗",
	"star": "⋆", "circ": "∘", "bullet": "∙", "oplus": "⊕", "ominus": "⊖",
	"otimes": "⊗", "oslash": "⊘", "odot": "⊙",
	# 关系符
	"leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠",
	"approx": "≈", "sim": "∼", "simeq": "≃", "cong": "≅", "equiv": "≡",
	"propto": "∝", "ll": "≪", "gg": "≫", "prec": "≺", "succ": "≻",
	"subset": "⊂", "supset": "⊃", "subseteq": "⊆", "supseteq": "⊇",
	"in": "∈", "ni": "∋", "notin": "∉", "cup": "∪", "cap": "∩",
	"setminus": "∖", "emptyset": "∅", "varnothing": "∅",
	"forall": "∀", "exists": "∃", "nexists": "∄", "neg": "¬", "lnot": "¬",
	"land": "∧", "wedge": "∧", "lor": "∨", "vee": "∨",
	# 箭头
	"to": "→", "rightarrow": "→", "leftarrow": "←", "gets": "←",
	"Rightarrow": "⇒", "Leftarrow": "⇐", "leftrightarrow": "↔",
	"Leftrightarrow": "⇔", "iff": "⇔", "implies": "⟹", "mapsto": "↦",
	"uparrow": "↑", "downarrow": "↓", "updownarrow": "↕", "nearrow": "↗",
	"searrow": "↘", "swarrow": "↙", "nwarrow": "↖",
	# 大型运算符与常见符号
	"sum": "∑", "prod": "∏", "coprod": "∐", "int": "∫", "iint": "∬",
	"iiint": "∭", "oint": "∮", "bigcup": "⋃", "bigcap": "⋂",
	"infty": "∞", "partial": "∂", "nabla": "∇", "hbar": "ℏ", "ell": "ℓ",
	"Re": "ℜ", "Im": "ℑ", "wp": "℘", "aleph": "ℵ", "angle": "∠",
	"measuredangle": "∡", "degree": "°", "prime": "′",
	"ldots": "…", "dots": "…", "cdots": "⋯", "vdots": "⋮", "ddots": "⋱",
	# 括号与定界符
	"langle": "⟨", "rangle": "⟩", "lfloor": "⌊", "rfloor": "⌋",
	"lceil": "⌈", "rceil": "⌉", "lvert": "|", "rvert": "|", "vert": "|",
	"lVert": "‖", "rVert": "‖", "Vert": "‖", "top": "⊤", "bot": "⊥",
	"perp": "⊥", "parallel": "∥", "triangle": "△", "square": "□",
	"diamond": "◇", "checkmark": "✓", "because": "∵", "therefore": "∴",
	"flat": "♭", "natural": "♮", "sharp": "♯", "backslash": "\\",
}

# 函数名（原样输出，不映射为符号）
const FUNCTION_NAMES: Array[String] = [
	"sin", "cos", "tan", "cot", "sec", "csc",
	"sinh", "cosh", "tanh", "coth",
	"arcsin", "arccos", "arctan",
	"log", "ln", "lg", "exp",
	"lim", "limsup", "liminf", "max", "min", "sup", "inf",
	"det", "dim", "ker", "deg", "gcd", "hom", "arg", "Pr",
]

# 上标字符映射（仅包含 Unicode 存在的字符）
const SUPERSCRIPTS: Dictionary = {
	"0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
	"5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
	"+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
	"a": "ᵃ", "b": "ᵇ", "c": "ᶜ", "d": "ᵈ", "e": "ᵉ", "f": "ᶠ", "g": "ᵍ",
	"h": "ʰ", "i": "ⁱ", "j": "ʲ", "k": "ᵏ", "l": "ˡ", "m": "ᵐ", "n": "ⁿ",
	"o": "ᵒ", "p": "ᵖ", "r": "ʳ", "s": "ˢ", "t": "ᵗ", "u": "ᵘ", "v": "ᵛ",
	"w": "ʷ", "x": "ˣ", "y": "ʸ", "z": "ᶻ",
}

# 下标字符映射
const SUBSCRIPTS: Dictionary = {
	"0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄",
	"5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
	"+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
	"a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ", "l": "ₗ",
	"m": "ₘ", "n": "ₙ", "o": "ₒ", "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ",
	"u": "ᵤ", "v": "ᵥ", "x": "ₓ",
}

# \mathbb 字母映射（黑板粗体）
const BLACKBOARD: Dictionary = {
	"A": "𝔸", "B": "𝔹", "C": "ℂ", "D": "𝔻", "E": "𝔼", "F": "𝔽",
	"H": "ℍ", "N": "ℕ", "P": "ℙ", "Q": "ℚ", "R": "ℝ", "Z": "ℤ",
}


# --- Public Static Functions ---

# 把 LaTeX 公式原文转为可读的 Unicode 纯文本
# [param p_latex]: 公式原文（不含 $ 或 \( \) 定界符）
# [return]: 纯文本；空输入返回空串
static func convert(p_latex: String) -> String:
	if p_latex.is_empty():
		return ""
	
	var state: _ParserState = _ParserState.new()
	state.src = p_latex
	var text: String = _join_atoms(_parse_group(state, ""))
	text = _normalize_spaces(text)
	if text.length() > MAX_OUTPUT_LENGTH:
		text = text.substr(0, MAX_OUTPUT_LENGTH) + "…"
	return text


# --- Private Static Functions ---

# 解析一个分组，直到遇到 p_stop（"}" 或 "" 表示直到输入结束）
# 返回"原子"数组：普通字符逐个成原子，便于 ^ / _ 只作用于前一个原子
static func _parse_group(p_state: _ParserState, p_stop: String) -> Array[String]:
	var atoms: Array[String] = []
	var src: String = p_state.src
	var src_len: int = src.length()
	
	while p_state.pos < src_len:
		var ch: String = src[p_state.pos]
		
		if not p_stop.is_empty() and ch == p_stop:
			p_state.pos += 1
			break
		if ch == "}" and p_stop.is_empty():
			# 顶层多余的右花括号：跳过
			p_state.pos += 1
			continue
		if ch == "{":
			p_state.pos += 1
			var inner: String = _parse_braced(p_state)
			if not inner.is_empty():
				atoms.append(inner)
			continue
		if ch == "\\":
			var cmd_text: String = _parse_command(p_state)
			if not cmd_text.is_empty():
				atoms.append(cmd_text)
			continue
		if ch == "^" or ch == "_":
			p_state.pos += 1
			var script_text: String = _parse_script_argument(p_state)
			var is_super: bool = ch == "^"
			if atoms.is_empty():
				var standalone: String = _apply_script("", script_text, is_super)
				if not standalone.is_empty():
					atoms.append(standalone)
			else:
				atoms[atoms.size() - 1] = _apply_script(atoms[atoms.size() - 1], script_text, is_super)
			continue
		if ch == "~" or ch == "&":
			p_state.pos += 1
			atoms.append(" ")
			continue
		if ch == "\n" or ch == "\r" or ch == "\t":
			p_state.pos += 1
			atoms.append(" ")
			continue
		
		atoms.append(ch)
		p_state.pos += 1
	
	return atoms


# 解析花括号分组：调用时 p_state.pos 必须指向 "{" 之后
static func _parse_braced(p_state: _ParserState) -> String:
	if p_state.depth >= MAX_DEPTH:
		_skip_balanced_group(p_state)
		return ""
	p_state.depth += 1
	var inner: String = _join_atoms(_parse_group(p_state, "}"))
	p_state.depth -= 1
	return inner


# 跳过一个已进入 "{" 之后的花括号分组（不做解析，仅用于深度超限时丢弃）
static func _skip_balanced_group(p_state: _ParserState) -> void:
	var src: String = p_state.src
	var src_len: int = src.length()
	var depth: int = 1
	while p_state.pos < src_len and depth > 0:
		var ch: String = src[p_state.pos]
		if ch == "\\" and p_state.pos + 1 < src_len:
			p_state.pos += 2
			continue
		if ch == "{":
			depth += 1
		elif ch == "}":
			depth -= 1
		p_state.pos += 1


# 解析一个 LaTeX 参数（{...} 分组、单个命令或单个字符）
static func _parse_argument(p_state: _ParserState) -> String:
	_skip_spaces(p_state)
	if p_state.pos >= p_state.src.length():
		return ""
	var ch: String = p_state.src[p_state.pos]
	if ch == "{":
		p_state.pos += 1
		return _parse_braced(p_state)
	if ch == "\\":
		return _parse_command(p_state)
	p_state.pos += 1
	return ch


# 解析上下标参数（{...} 分组、单个命令或单个字符）
static func _parse_script_argument(p_state: _ParserState) -> String:
	_skip_spaces(p_state)
	if p_state.pos >= p_state.src.length():
		return ""
	var ch: String = p_state.src[p_state.pos]
	if ch == "{":
		p_state.pos += 1
		return _parse_braced(p_state)
	if ch == "\\":
		return _parse_command(p_state)
	p_state.pos += 1
	return ch


# 解析一个反斜杠命令
static func _parse_command(p_state: _ParserState) -> String:
	var src: String = p_state.src
	var src_len: int = src.length()
	p_state.pos += 1  # 消费 "\"
	if p_state.pos >= src_len:
		return ""
	
	var ch: String = src[p_state.pos]
	
	# 1. 非字母命令：符号、间距或转义字符
	if not _is_alpha(ch):
		p_state.pos += 1
		if ch == "\\":
			# \\ 表示换行，可能带可选间距 [4pt]
			_skip_optional_bracket(p_state)
			return "\n"
		return _single_char_command(ch)
	
	# 2. 读取命令名（连续字母）及其后的星号变体
	var name_start: int = p_state.pos
	while p_state.pos < src_len and _is_alpha(src[p_state.pos]):
		p_state.pos += 1
	var cmd_name: String = src.substr(name_start, p_state.pos - name_start)
	if p_state.pos < src_len and src[p_state.pos] == "*":
		p_state.pos += 1
	
	match cmd_name:
		"frac", "dfrac", "tfrac", "cfrac":
			return _parse_frac(p_state)
		"sqrt":
			return _parse_sqrt(p_state)
		"text", "textrm", "textbf", "textit", "textsf", "texttt", "mbox", "operatorname":
			return _parse_text_argument(p_state)
		"mathrm", "mathbf", "mathit", "mathsf", "mathtt", "mathcal", "mathscr", "mathfrak":
			return _parse_argument(p_state)
		"mathbb":
			return _parse_blackboard(p_state)
		"left", "right":
			return _parse_left_right(p_state)
		"begin", "end":
			_parse_env_name(p_state)
			return ""
		"overline", "bar":
			return _apply_accent(_parse_argument(p_state), "\u0305")
		"underline":
			return _apply_accent(_parse_argument(p_state), "\u0332")
		"hat", "widehat":
			return _apply_accent(_parse_argument(p_state), "\u0302")
		"tilde", "widetilde":
			return _apply_accent(_parse_argument(p_state), "\u0303")
		"vec":
			return _apply_accent(_parse_argument(p_state), "\u20d7")
		"dot":
			return _apply_accent(_parse_argument(p_state), "\u0307")
		"ddot":
			return _apply_accent(_parse_argument(p_state), "\u0308")
		"binom", "dbinom", "tbinom":
			var top_text: String = _parse_argument(p_state)
			var bottom_text: String = _parse_argument(p_state)
			return "C(%s,%s)" % [top_text, bottom_text]
		"mod", "bmod":
			return " mod "
		"pmod":
			return " (mod %s)" % _parse_argument(p_state)
		"hspace", "vspace", "phantom", "hphantom", "vphantom", "color", "label", "ref", "eqref":
			_parse_argument(p_state)
			return ""
		"textcolor":
			_parse_argument(p_state)
			return _parse_argument(p_state)
		"tag":
			return " (%s)" % _parse_argument(p_state)
		"quad":
			return " "
		"qquad":
			return "  "
		"limits", "nolimits", "displaystyle", "textstyle", "scriptstyle", "scriptscriptstyle", "nonumber", "notag":
			return ""
	
	if SYMBOLS.has(cmd_name):
		return SYMBOLS[cmd_name]
	if cmd_name in FUNCTION_NAMES:
		return cmd_name
	
	# 未知命令：去掉反斜杠保留名字
	return cmd_name


# 非字母单字符命令
static func _single_char_command(p_ch: String) -> String:
	match p_ch:
		",", ":", ";", " ", "\t", "\n":
			return " "
		"!":
			return ""
		"{", "}", "%", "$", "_", "#", "(", ")", "[", "]":
			return p_ch
		"&":
			return " "
		"|":
			return "‖"
	return p_ch


# \frac：分子/分母按需加括号
static func _parse_frac(p_state: _ParserState) -> String:
	var numerator: String = _parse_argument(p_state)
	var denominator: String = _parse_argument(p_state)
	return _wrap_fraction_part(numerator) + "/" + _wrap_fraction_part(denominator)


# 分式两侧：单原子不加括号，多字符复合表达式加括号
static func _wrap_fraction_part(p_text: String) -> String:
	var text: String = p_text.strip_edges()
	if text.is_empty():
		return "?"
	if text.length() <= 1:
		return text
	if _is_simple_atom(text):
		return text
	return "(" + text + ")"


# 是否为无需加括号的简单原子
# [规则] 以下都算简单原子（括号/根号后允许跟上下标、撇号、组合字符）：
#   - 单个字母/符号（含 Unicode 字符）及其上下标，如 x、x²、π、x̄
#   - 纯数字（可含小数点），如 12、3.14
#   - 整体被一对圆括号/方括号包住的表达式，如 (x+1)²
#   - √ 后紧跟配对括号，如 √(π)
# 反例：2a（两个主原子）、sin x（含空格）、a/b（含除号）、∑…（大型运算符）都需要加括号。
static func _is_simple_atom(p_text: String) -> bool:
	var text: String = p_text.strip_edges()
	if text.is_empty():
		return false
	
	var i: int = 0
	var ch: String = text[0]
	
	if ch == "(" or ch == "[":
		var close_delim: String = ")" if ch == "(" else "]"
		var close_pos: int = _find_matching_close(text, 0, ch, close_delim)
		if close_pos == -1:
			return false
		i = close_pos + 1
	elif ch == "√":
		i = 1
		if i < text.length() and text[i] == "(":
			var close_pos: int = _find_matching_close(text, i, "(", ")")
			if close_pos == -1:
				return false
			i = close_pos + 1
	elif ch in "∑∏∐∫∬∭∮⋃⋂":
		return false
	elif _is_ascii_digit(ch):
		i = 1
		while i < text.length() and (_is_ascii_digit(text[i]) or text[i] == "."):
			i += 1
	elif _is_alpha(ch) or ch.unicode_at(0) >= 128:
		i = 1
	else:
		return false
	
	# 主原子后面只允许跟上下标字符、撇号或组合字符
	while i < text.length():
		var tail: String = text[i]
		if _is_script_char(tail) or tail == "′":
			i += 1
			continue
		var tail_code: int = tail.unicode_at(0)
		if (tail_code >= 0x0300 and tail_code <= 0x036F) \
				or (tail_code >= 0x20D0 and tail_code <= 0x20FF):
			i += 1
			continue
		return false
	
	return true


# 在 p_text 中查找与 p_open_idx 处开括号配对的闭括号位置；找不到返回 -1
static func _find_matching_close(p_text: String, p_open_idx: int, p_open: String, p_close: String) -> int:
	var depth: int = 0
	for i in range(p_open_idx, p_text.length()):
		var ch: String = p_text[i]
		if ch == p_open:
			depth += 1
		elif ch == p_close:
			depth -= 1
			if depth == 0:
				return i
	return -1


# 是否为上下标字符（由映射表反查）
static func _is_script_char(p_ch: String) -> bool:
	for value: String in SUPERSCRIPTS.values():
		if value == p_ch:
			return true
	for value: String in SUBSCRIPTS.values():
		if value == p_ch:
			return true
	return false


# 是否为 ASCII 数字
static func _is_ascii_digit(p_ch: String) -> bool:
	return p_ch >= "0" and p_ch <= "9"


# \sqrt[n]{x}
static func _parse_sqrt(p_state: _ParserState) -> String:
	_skip_spaces(p_state)
	var index_text: String = ""
	if p_state.pos < p_state.src.length() and p_state.src[p_state.pos] == "[":
		var close_pos: int = p_state.src.find("]", p_state.pos + 1)
		if close_pos != -1:
			var raw_index: String = p_state.src.substr(p_state.pos + 1, close_pos - p_state.pos - 1)
			index_text = _apply_script("", _convert_fragment(p_state, raw_index), true)
			p_state.pos = close_pos + 1
	var body_text: String = _parse_argument(p_state).strip_edges()
	return index_text + "√(" + body_text + ")"


# 递归转换一段独立的 LaTeX 片段（如根号指数）
static func _convert_fragment(p_state: _ParserState, p_text: String) -> String:
	if p_state.depth >= MAX_DEPTH:
		return p_text
	var sub_state: _ParserState = _ParserState.new()
	sub_state.src = p_text
	sub_state.depth = p_state.depth + 1
	return _join_atoms(_parse_group(sub_state, ""))


# \mathbb{R} 等黑板粗体字母
static func _parse_blackboard(p_state: _ParserState) -> String:
	var inner: String = _parse_argument(p_state).strip_edges()
	if inner.length() == 1 and BLACKBOARD.has(inner):
		return BLACKBOARD[inner]
	return inner


# \left / \right：只处理隐藏定界符 "."，其余定界符交给主循环按普通字符处理
static func _parse_left_right(p_state: _ParserState) -> String:
	_skip_spaces(p_state)
	if p_state.pos < p_state.src.length() and p_state.src[p_state.pos] == ".":
		p_state.pos += 1
	return ""


# 文本类命令（\text、\operatorname 等）：内容按原始文本处理
static func _parse_text_argument(p_state: _ParserState) -> String:
	_skip_spaces(p_state)
	if p_state.pos >= p_state.src.length():
		return ""
	var ch: String = p_state.src[p_state.pos]
	if ch == "{":
		p_state.pos += 1
		return _unescape_text(_parse_raw_group_content(p_state))
	if ch == "\\":
		return _parse_command(p_state)
	p_state.pos += 1
	return ch


# 读取原始分组内容（不做命令解析），调用时 pos 指向 "{" 之后
# 返回内容不含最外层花括号，内部转义序列原样保留
static func _parse_raw_group_content(p_state: _ParserState) -> String:
	var src: String = p_state.src
	var src_len: int = src.length()
	var start: int = p_state.pos
	var depth: int = 1
	while p_state.pos < src_len:
		var ch: String = src[p_state.pos]
		if ch == "\\" and p_state.pos + 1 < src_len:
			p_state.pos += 2
			continue
		if ch == "{":
			depth += 1
		elif ch == "}":
			depth -= 1
			if depth == 0:
				var content: String = src.substr(start, p_state.pos - start)
				p_state.pos += 1
				return content
		p_state.pos += 1
	return src.substr(start, p_state.pos - start)


# 读取 \begin{...} / \end{...} 的环境名并丢弃
static func _parse_env_name(p_state: _ParserState) -> void:
	_skip_spaces(p_state)
	if p_state.pos < p_state.src.length() and p_state.src[p_state.pos] == "{":
		p_state.pos += 1
		_parse_raw_group_content(p_state)


# 还原文本命令里的反斜杠转义
static func _unescape_text(p_text: String) -> String:
	var result: String = ""
	var i: int = 0
	while i < p_text.length():
		var ch: String = p_text[i]
		if ch == "\\" and i + 1 < p_text.length():
			var next_ch: String = p_text[i + 1]
			match next_ch:
				"\\":
					result += "\n"
				",", ":", ";", " ":
					result += " "
				"!":
					pass
				_:
					result += next_ch
			i += 2
			continue
		result += ch
		i += 1
	return result


# 给内容加上组合重音符号（近似上划线、帽子等）
static func _apply_accent(p_text: String, p_mark: String) -> String:
	var text: String = p_text.strip_edges()
	if text.is_empty():
		return ""
	if text.length() == 1:
		return text + p_mark
	var result: String = ""
	for i in range(text.length()):
		result += text[i] + p_mark
	return result


# 把上下标应用到前一个原子
static func _apply_script(p_atom: String, p_script: String, p_is_super: bool) -> String:
	# 公式里上下标内的空白无意义，先压缩掉，便于整体映射为 Unicode 上下标字符
	var script_text: String = p_script.strip_edges()
	script_text = script_text.replace(" ", "").replace("\t", "").replace("\n", "")
	if script_text.is_empty():
		return p_atom
	var mapped: String = _map_script(script_text, p_is_super)
	if not mapped.is_empty():
		return p_atom + mapped
	var marker: String = "^" if p_is_super else "_"
	if script_text.length() == 1:
		return p_atom + marker + script_text
	return p_atom + marker + "(" + script_text + ")"


# 尝试把整段上下标文本映射为 Unicode 上下标字符；不可完整映射时返回空串
static func _map_script(p_text: String, p_is_super: bool) -> String:
	var table: Dictionary = SUPERSCRIPTS if p_is_super else SUBSCRIPTS
	var result: String = ""
	for i in range(p_text.length()):
		var ch: String = p_text[i]
		if not table.has(ch):
			return ""
		result += table[ch]
	return result


# 跳过空白字符
static func _skip_spaces(p_state: _ParserState) -> void:
	var src: String = p_state.src
	var src_len: int = src.length()
	while p_state.pos < src_len and (src[p_state.pos] == " " or src[p_state.pos] == "\t" \
			or src[p_state.pos] == "\n" or src[p_state.pos] == "\r"):
		p_state.pos += 1


# 跳过可选的方括号参数（如 \\[4pt]）
static func _skip_optional_bracket(p_state: _ParserState) -> void:
	if p_state.pos < p_state.src.length() and p_state.src[p_state.pos] == "[":
		var close_pos: int = p_state.src.find("]", p_state.pos + 1)
		if close_pos != -1:
			p_state.pos = close_pos + 1


# 是否为 ASCII 字母
static func _is_alpha(p_ch: String) -> bool:
	return (p_ch >= "a" and p_ch <= "z") or (p_ch >= "A" and p_ch <= "Z")


# 是否为 ASCII 字母或数字
static func _is_ascii_alnum(p_ch: String) -> bool:
	return _is_alpha(p_ch) or (p_ch >= "0" and p_ch <= "9")


# 拼接原子数组
static func _join_atoms(p_atoms: Array[String]) -> String:
	var result: String = ""
	for atom: String in p_atoms:
		result += atom
	return result


# 压缩多余空白，并清理每行首尾空格与紧贴括号内侧的空白
static func _normalize_spaces(p_text: String) -> String:
	var result: String = ""
	var prev_space: bool = true
	for i in range(p_text.length()):
		var ch: String = p_text[i]
		if ch == " " or ch == "\t" or ch == "\r":
			if not prev_space:
				result += " "
				prev_space = true
		elif ch == "\n":
			if result.ends_with(" "):
				result = result.left(-1)
			result += "\n"
			prev_space = true
		else:
			result += ch
			prev_space = false
	result = result.strip_edges()
	# LaTeX 数学模式下空白无意义：去掉紧贴括号内侧的空白，如 "( a/b )" → "(a/b)"
	while true:
		var next_text: String = result.replace("( ", "(").replace("[ ", "[") \
				.replace(" )", ")").replace(" ]", "]")
		if next_text == result:
			break
		result = next_text
	return result
