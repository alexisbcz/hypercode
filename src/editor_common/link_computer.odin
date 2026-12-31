// Ported from vscode/src/vs/editor/common/languages/linkComputer.ts (MIT)
package editor_common

import "hc:base"

// How far `http://`, `https://` or `file://` has been read. Upstream lets callers pass a state machine; nobody does.
@(private = "file")
State :: enum u8 {
	Invalid,
	Start,
	H,
	HT,
	HTT,
	HTTP,
	F,
	FI,
	FIL,
	Before_Colon,
	After_Colon,
	Almost_There,
	End,
	Accept,
}

@(private = "file")
next_state :: proc "contextless" (state: State, unit: u16) -> State {
	c := unit | 0x20 if (unit >= 'A' && unit <= 'Z') else unit
	#partial switch state {
	case .Start:
		if c == 'h' do return .H
		if c == 'f' do return .F
	case .H: if c == 't' do return .HT
	case .HT: if c == 't' do return .HTT
	case .HTT: if c == 'p' do return .HTTP
	case .HTTP:
		if c == 's' do return .Before_Colon
		if c == ':' do return .After_Colon
	case .F: if c == 'i' do return .FI
	case .FI: if c == 'l' do return .FIL
	case .FIL: if c == 'e' do return .Before_Colon
	case .Before_Colon: if c == ':' do return .After_Colon
	case .After_Colon: if c == '/' do return .Almost_There
	case .Almost_There: if c == '/' do return .End
	}
	return .Invalid
}

@(private = "file")
Character_Class :: enum u8 {
	None,
	Force_Termination,
	Cannot_End_In,
}

@(private = "file")
classify :: proc "contextless" (unit: u16) -> Character_Class {
	switch unit {
	case ' ', '\t', '<', '>', '\'', '"', '、', '。', '｡', '､', '，', '．', '：', '；', '‘', '〈', '「', '『', '〔', '（', '［', '｛', '｢', '｣', '｝', '］', '）', '〕', '』', '」', '〉', '’', '｀', '～', '…', '|':
		return .Force_Termination
	case '.', ',', ';', ':':
		return .Cannot_End_In
	}
	return .None
}

@(private = "file")
create_link :: proc(line: string16, line_number, begin, end: int, allocator := context.allocator) -> Link {
	// Do not allow to end link in certain characters...
	last := end - 1
	for {
		if classify(line[last]) != .Cannot_End_In do break
		last -= 1
		if last <= begin do break
	}
	// Handle links enclosed in parens, square brackets and curlys: the closing one is not a part of the link.
	if begin > 0 {
		before, after := line[begin - 1], line[last]
		if (before == '(' && after == ')') || (before == '[' && after == ']') || (before == '{' && after == '}') do last -= 1
	}
	return {
		range = {line_number, begin + 1, line_number, last + 2},
		url = base.utf16_to_string(line[begin:last + 1], allocator),
	}
}

// All links of the document. Expensive: runs in a job, see editor_worker.odin. Free with links_destroy.
compute_links :: proc(model: ^Worker_Text_Model, job: ^base.Job = nil, allocator := context.allocator) -> []Link {
	result := make([dynamic]Link, allocator)
	for i in 1 ..= worker_text_model_get_line_count(model) {
		if job != nil && i & 0xff == 0 && base.job_is_cancelled(job) do break
		line := worker_text_model_get_line_content(model, i)
		begin := 0
		begin_unit: u16
		state := State.Start
		has_open_parens, has_open_square_bracket, in_square_brackets, has_open_curly_bracket: bool

		for j in 0 ..< len(line) {
			reset := false
			unit := line[j]
			#partial switch state {
			case .Accept:
				class: Character_Class
				switch unit {
				case '(': has_open_parens = true
				case ')': class = .None if has_open_parens else .Force_Termination
				case '[':
					in_square_brackets = true
					has_open_square_bracket = true
				case ']':
					in_square_brackets = false
					class = .None if has_open_square_bracket else .Force_Termination
				case '{': has_open_curly_bracket = true
				case '}': class = .None if has_open_curly_bracket else .Force_Termination
				case '\'', '"', '`':
					// allowed inside links only if the link is wrapped by some other quote character
					quoted := begin_unit == '\'' || begin_unit == '"' || begin_unit == '`'
					class = .None if quoted && begin_unit != unit else .Force_Termination
				case '*': class = .Force_Termination if begin_unit == '*' else .None // ends a link that began with `*`
				case ' ': class = .None if in_square_brackets else .Force_Termination // allowed between [ and ]
				case: class = classify(unit)
				}
				if class == .Force_Termination {
					append(&result, create_link(line, i, begin, j, allocator))
					reset = true
				}
			case .End:
				class := Character_Class.None
				if unit == '[' do has_open_square_bracket = true // the authority part may be an IPv6 address
				else do class = classify(unit)
				if class == .Force_Termination do reset = true
				else do state = .Accept
			case:
				state = next_state(state, unit)
				reset = state == .Invalid
			}
			if reset {
				state = .Start
				has_open_parens = false
				has_open_square_bracket = false
				has_open_curly_bracket = false
				begin = j + 1 // where the link may start
				begin_unit = unit
			}
		}
		if state == .Accept do append(&result, create_link(line, i, begin, len(line), allocator))
	}
	return result[:]
}

// Frees links whose urls are texts from compute_links.
links_destroy :: proc(links: []Link, allocator := context.allocator) {
	for link in links do if url, ok := link.url.(string); ok do delete(url, allocator)
	delete(links, allocator)
}
