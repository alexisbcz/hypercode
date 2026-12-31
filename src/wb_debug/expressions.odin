// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/common/debugModel.ts (MIT).
// Values of the debugged program: scopes, variables, watch expressions and results in the console. Children are asked for when somebody
// wants to see them, and long arrays come in ranges.
package wb_debug

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dap"
import ec "hc:editor_common"
import wb "hc:workbench"

@(private)
Expression_Kind :: enum u8 {
	Root, // of a stack frame; its children are the scopes
	Scope,
	Variable,
	Range, // a part of a long array
	Watch,
	Result, // of the console or a hover
	Problem, // the text of an error in place of the children
}

@(private)
Load_State :: enum u8 {
	None,
	Loading,
	Done,
}

@(private)
Expression :: struct {
	handle:           Handle,
	d:                ^Debug,
	kind:             Expression_Kind,
	session:          Handle,
	frame:            Handle, // where it was evaluated
	parent:           ^Expression,
	id:               string, // the same after a step for the same variable
	name, value, type: string,
	evaluate_name:    string,
	memory_reference: string,
	hint_kind:        string, // "property", "method", "class", "data", "event", "baseClass", "innerClass", "interface", "virtual", ...
	visibility:       string,
	read_only:        bool,
	lazy:             bool, // the value is asked for by a click
	reference:        int, // of the children; 0 = none
	named, indexed:   int,
	start:            int, // of a range
	declaration:      int, // references for LOCATIONS, 0 = none
	value_location:   int,
	expensive:        bool, // scope
	range:            Maybe(ec.Range), // scope
	available:        bool, // the last evaluation succeeded
	value_changed:    bool, // since the last stop
	children:         [dynamic]^Expression,
	load:             Load_State,
	serial:           int, // of the newest request; older answers are void
	busy:             bool, // being evaluated
	stamp_frame:      Handle, // watch: what the value was made for
	stamp_epoch:      int,
}

@(private)
NOT_AVAILABLE :: "not available"

@(private)
CHUNK :: 100

// All strings of an expression, for creation and destruction.
@(private = "file")
set_text :: proc(dst: ^string, s: string) {
	if dst^ != s do wb.sh_assign(dst, s)
}

@(private)
expression_create :: proc(d: ^Debug, kind: Expression_Kind, name: string, session: Handle = 0, id := "") -> ^Expression {
	e := wb.sh_new(Expression)
	e.d, e.kind, e.session = d, kind, session
	e.children.allocator = heap()
	e.name = wb.sh_clone(name)
	e.id = wb.sh_clone(id if id != "" else base.generate_uuid(context.temp_allocator))
	e.available = kind != .Watch && kind != .Result
	e.stamp_epoch = -1
	e.handle = handle_add(e)
	return e
}

@(private)
expression_destroy :: proc(e: ^Expression) {
	if e == nil do return
	handle_remove(e.handle)
	expression_drop_children(e)
	delete(e.children)
	for s in ([?]string{e.id, e.name, e.value, e.type, e.evaluate_name, e.memory_reference, e.hint_kind, e.visibility}) do wb.sh_drop(s)
	free(e, heap())
}

@(private = "file")
expression_drop_children :: proc(e: ^Expression) {
	for c in e.children do expression_destroy(c)
	clear(&e.children)
}

@(private)
expression_forget :: proc(e: ^Expression) {
	if e == nil do return
	expression_drop_children(e)
	e.load = .None
	e.serial += 1
}

@(private)
expression_has_children :: proc(e: ^Expression) -> bool {
	return e.kind == .Root || (e.reference > 0 && !e.lazy)
}

@(private)
expression_rename :: proc(e: ^Expression, name: string) {
	set_text(&e.name, name)
	e.stamp_epoch = -1
}

// "name: value"
@(private)
expression_text :: proc(e: ^Expression) -> string {
	if e.name == "" do return e.value
	return fmt.tprintf("%s: %s", e.name, e.value)
}

@(private = "file")
apply_hint :: proc(e: ^Expression, hint: Maybe(dap.Variable_Presentation_Hint)) {
	h, ok := hint.?
	set_text(&e.hint_kind, h.kind if ok else "")
	set_text(&e.visibility, h.visibility if ok else "")
	e.lazy = ok && (h.lazy.? or_else false)
	e.read_only = false
	if ok do for a in h.attributes do if a == "readOnly" do e.read_only = true
}

@(private = "file")
set_value :: proc(e: ^Expression, value: string) {
	s := get_session(e.session)
	e.value_changed = false
	if s != nil {
		if old, known := s.last_values[e.id]; known {
			e.value_changed = old != value && old != NOT_AVAILABLE
			if old != value {
				s.last_values[e.id] = wb.sh_clone(value)
				wb.sh_drop(old)
			}
		} else {
			// Only what was on the screen gets here, but a long session sees much
			if len(s.last_values) > 50_000 {
				for k, v in s.last_values {
					wb.sh_drop(k)
					wb.sh_drop(v)
				}
				clear(&s.last_values)
			}
			s.last_values[wb.sh_clone(e.id)] = wb.sh_clone(value)
		}
	}
	set_text(&e.value, value)
}

@(private)
expression_problem :: proc(parent: ^Expression, text: string) {
	e := expression_create(parent.d, .Problem, "", parent.session, fmt.tprintf("problem:%s", parent.id))
	e.parent = parent
	e.available = false
	set_text(&e.value, text)
	append(&parent.children, e)
}

// ---- Requests

// Sends a request. Without a connection the answer is an error, which comes later as any other.
@(private)
ask :: proc(s: ^Session, type: dap.Request_Type($A, $R), arguments: A, data: rawptr, done: proc(data: rawptr, body: ^R, err: base.Error), options := dap.Request_Options{}) -> int {
	if s != nil && s.connection != nil do return dap.connection_request_call(s.connection, type, arguments, data, done, options)
	Late :: struct {
		data: rawptr,
		done: proc(data: rawptr, body: ^R, err: base.Error),
	}
	late := wb.sh_new(Late)
	late^ = {data, done}
	base.set_timeout(0, late, proc(data: rawptr) {
		l := (^Late)(data)
		body: R
		l.done(l.data, &body, base.error_create("The debug session has ended.", code = dap.ERROR_CONNECTION_CLOSED))
		free(l, heap())
	})
	return 0
}

@(private)
value_format :: proc(s: ^Session) -> Maybe(dap.Value_Format) {
	if s != nil && s.d.format_hex && s.caps.supports_value_formatting_options do return dap.Value_Format{hex = true}
	return nil
}

@(private = "file")
Load_Part :: enum u8 {
	All,
	Named,
	Indexed,
}

@(private = "file")
Loading :: struct {
	e:      Handle,
	serial: int,
	part:   Load_Part,
}

// Asks for the children, once. `.Variables` is fired when they are there.
@(private)
expression_load :: proc(e: ^Expression) {
	if e == nil || e.load != .None || !expression_has_children(e) do return
	s := get_session(e.session)
	e.load = .Loading
	e.serial += 1
	if e.kind == .Root {
		f := get_frame(e.frame)
		l := wb.sh_new(Loading)
		l^ = {e.handle, e.serial, .All}
		ask(s, dap.SCOPES, dap.Scopes_Arguments{f.id if f != nil else 0}, l, on_scopes)
		return
	}
	request_children(e, .All if e.indexed == 0 else .Named if e.named > 0 else .Indexed)
}

@(private = "file")
request_children :: proc(e: ^Expression, part: Load_Part) {
	s := get_session(e.session)
	arguments := dap.Variables_Arguments{variables_reference = e.reference, format = value_format(s)}
	switch part {
	case .All:
	case .Named: arguments.filter = .Named
	case .Indexed:
		size := CHUNK
		for e.indexed > size * CHUNK do size *= CHUNK
		if e.indexed > size {
			for at := 0; at < e.indexed; at += size {
				start, count := e.start + at, min(size, e.indexed - at)
				name := fmt.tprintf("[%d..%d]", start, start + count - 1)
				c := expression_create(e.d, .Range, name, e.session, fmt.tprintf("%s:%s", e.id, name))
				c.parent, c.frame = e, e.frame
				c.reference, c.indexed, c.start = e.reference, count, start
				append(&e.children, c)
			}
			e.load = .Done
			changed(e.d, {.Variables}, s)
			return
		}
		arguments.filter = .Indexed
		arguments.start, arguments.count = e.start, e.indexed
	}
	l := wb.sh_new(Loading)
	l^ = {e.handle, e.serial, part}
	ask(s, dap.VARIABLES, arguments, l, on_variables)
}

@(private = "file")
on_scopes :: proc(data: rawptr, body: ^dap.Scopes_Response_Body, err: base.Error) {
	l := (^Loading)(data)^
	free(data, heap())
	e := get_expression(l.e)
	if e == nil || e.serial != l.serial do return
	e.load = .Done
	if err != nil {
		if !base.is_cancellation_error(err) do expression_problem(e, base.get_error_message(err))
	} else {
		f := get_frame(e.frame)
		names := make(map[string]int, context.temp_allocator)
		for v in body.scopes {
			n := names[v.name]
			names[v.name] = n + 1
			c := expression_create(e.d, .Scope, v.name, e.session, fmt.tprintf("scope:%s:%s:%d", f.name if f != nil else "", v.name, n))
			c.parent, c.frame = e, e.frame
			c.reference, c.named, c.indexed = v.variables_reference, maybe_int(v.named_variables), maybe_int(v.indexed_variables)
			c.expensive = v.expensive
			set_text(&c.hint_kind, v.presentation_hint)
			if v.line != nil && v.end_line != nil {
				c.range = ec.Range{maybe_int(v.line), maybe_int(v.column, 1), maybe_int(v.end_line), maybe_int(v.end_column, 1)}
			}
			append(&e.children, c)
		}
	}
	changed(e.d, {.Variables}, get_session(e.session))
}

@(private = "file")
on_variables :: proc(data: rawptr, body: ^dap.Variables_Response_Body, err: base.Error) {
	l := (^Loading)(data)^
	free(data, heap())
	e := get_expression(l.e)
	if e == nil || e.serial != l.serial do return
	s := get_session(e.session)
	if err != nil {
		if !base.is_cancellation_error(err) do expression_problem(e, base.get_error_message(err))
		e.load = .Done
		changed(e.d, {.Variables}, s)
		return
	}
	names := make(map[string]int, context.temp_allocator)
	for c in e.children do names[c.name] += 1
	first := len(e.children)
	for v in body.variables {
		n := names[v.name]
		names[v.name] = n + 1
		append(&e.children, variable_create(e, v, n))
	}
	if s != nil && wb.sh_string(e.d.w, "debug.autoExpandLazyVariables", "auto") == "on" {
		for c in e.children[first:] do if c.lazy do expression_evaluate_lazy(c)
	}
	if l.part == .Named {
		request_children(e, .Indexed)
		return
	}
	e.load = .Done
	changed(e.d, {.Variables}, s)
}

@(private)
variable_create :: proc(parent: ^Expression, v: dap.Variable, duplicate := 0) -> ^Expression {
	c := expression_create(parent.d, .Variable, v.name, parent.session, fmt.tprintf("%s:%s:%d", parent.id, v.name, duplicate))
	c.parent, c.frame = parent, parent.frame
	apply_variable(c, v)
	return c
}

@(private = "file")
apply_variable :: proc(c: ^Expression, v: dap.Variable) {
	apply_hint(c, v.presentation_hint)
	set_text(&c.type, v.type)
	set_text(&c.evaluate_name, v.evaluate_name)
	set_text(&c.memory_reference, v.memory_reference)
	c.reference, c.named, c.indexed = v.variables_reference, maybe_int(v.named_variables), maybe_int(v.indexed_variables)
	c.declaration, c.value_location = maybe_int(v.declaration_location_reference), maybe_int(v.value_location_reference)
	set_value(c, v.value)
}

// Asks for the real value of a lazy variable: it is the only child of the placeholder.
@(private)
expression_evaluate_lazy :: proc(e: ^Expression) {
	if !e.lazy || e.busy do return
	e.busy = true
	ask(get_session(e.session), dap.VARIABLES, dap.Variables_Arguments{variables_reference = e.reference}, to_data(e.handle), proc(data: rawptr, body: ^dap.Variables_Response_Body, err: base.Error) {
		e := get_expression(to_handle(data))
		if e == nil do return
		e.busy = false
		if err != nil {
			set_text(&e.value, base.get_error_message(err))
			e.available = false
		} else if len(body.variables) == 1 {
			v := body.variables[0]
			if h, ok := v.presentation_hint.?; ok {
				h.lazy = false
				v.presentation_hint = h
			}
			apply_variable(e, v)
			e.available = true
			expression_forget(e)
		}
		changed(e.d, {.Variables}, get_session(e.session))
	})
}

// Computes a watch expression, a hover or an input of the console. `context_` is that of the protocol. `.Variables` or `.Console` is
// fired when the value is there.
@(private)
expression_evaluate :: proc(e: ^Expression, s: ^Session, f: ^Frame, context_: string, position: Maybe(ec.Position) = nil) {
	e.serial += 1
	e.session = s.handle if s != nil else 0
	e.frame = f.handle if f != nil else 0
	expression_forget(e)
	if s == nil || (f == nil && context_ != "repl") {
		set_text(&e.value, "Please start a debug session to evaluate expressions" if context_ == "repl" else NOT_AVAILABLE)
		set_text(&e.type, "")
		e.reference, e.available, e.busy = 0, false, false
		return
	}
	Evaluation :: struct {
		e:      Handle,
		serial: int,
	}
	arguments := dap.Evaluate_Arguments{expression = e.name, context_ = context_, format = value_format(s)}
	if f != nil {
		arguments.frame_id = f.id
		if at, ok := position.?; ok && f.source != nil {
			arguments.line, arguments.column, arguments.source = at.line_number, at.column, f.source.raw
		}
	}
	e.busy = true
	v := wb.sh_new(Evaluation)
	v^ = {e.handle, e.serial}
	ask(s, dap.EVALUATE, arguments, v, proc(data: rawptr, body: ^dap.Evaluate_Response_Body, err: base.Error) {
		v := (^Evaluation)(data)^
		free(data, heap())
		e := get_expression(v.e)
		if e == nil || e.serial != v.serial do return
		e.busy = false
		kinds: bit_set[Change_Kind] = {.Console} if e.kind == .Result else {.Variables}
		defer changed(e.d, kinds, get_session(e.session))
		if err != nil {
			set_value(e, base.get_error_message(err))
			set_text(&e.type, "")
			set_text(&e.memory_reference, "")
			e.reference, e.available, e.value_changed = 0, false, false
			return
		}
		e.available = true
		apply_hint(e, body.presentation_hint)
		set_text(&e.type, body.type)
		set_text(&e.memory_reference, body.memory_reference)
		e.reference, e.named, e.indexed = body.variables_reference, maybe_int(body.named_variables), maybe_int(body.indexed_variables)
		e.value_location = maybe_int(body.value_location_reference)
		set_value(e, body.result)
		if e.lazy && e.kind != .Watch do expression_evaluate_lazy(e)
	})
}

// ---- Editing

@(private)
expression_can_edit :: proc(e: ^Expression) -> bool {
	s := get_session(e.session)
	if s == nil || session_state(s) != .Stopped || e.read_only || !e.available do return false
	#partial switch e.kind {
	case .Variable: return s.caps.supports_set_variable || (s.caps.supports_set_expression && e.evaluate_name != "")
	case .Watch: return s.caps.supports_set_expression
	}
	return false
}

// Changes a value in the program. Errors show as a notification.
@(private)
expression_set :: proc(e: ^Expression, value: string) {
	s := get_session(e.session)
	if s == nil do return
	Setting :: struct {
		d, e: Handle,
	}
	// The answer is the new value. The scopes are not asked for again: Node would still give the old one (vscode issue 15520).
	finish :: proc(data: rawptr, body: ^$T, err: base.Error) {
		setting := (^Setting)(data)^
		free(data, heap())
		d := get_debug(setting.d)
		if d == nil do return
		if err != nil {
			wb.sh_report(d.w, err)
			return
		}
		if e := get_expression(setting.e); e != nil {
			if body.type != "" do set_text(&e.type, body.type)
			set_text(&e.memory_reference, body.memory_reference)
			e.reference, e.named, e.indexed = maybe_int(body.variables_reference), maybe_int(body.named_variables), maybe_int(body.indexed_variables)
			e.value_location = maybe_int(body.value_location_reference)
			expression_forget(e)
			set_value(e, body.value)
		}
		d.epoch += 1 // for the watch expressions
		changed(d, {.Variables, .Memory})
	}
	f := get_frame(e.frame)
	if f == nil do f = focused_frame(e.d)
	setting := wb.sh_new(Setting)
	setting^ = {e.d.handle, e.handle}
	parent := e.parent
	if e.kind == .Variable && parent != nil && s.caps.supports_set_variable {
		ask(s, dap.SET_VARIABLE, dap.Set_Variable_Arguments{variables_reference = parent.reference, name = e.name, value = value, format = value_format(s)}, setting, proc(data: rawptr, body: ^dap.Set_Variable_Response_Body, err: base.Error) {
			finish(data, body, err)
		})
		return
	}
	target := e.name if e.kind == .Watch else e.evaluate_name
	arguments := dap.Set_Expression_Arguments{expression = target, value = value, format = value_format(s)}
	if f != nil do arguments.frame_id = f.id
	ask(s, dap.SET_EXPRESSION, arguments, setting, proc(data: rawptr, body: ^dap.Set_Expression_Response_Body, err: base.Error) {
		finish(data, body, err)
	})
}

// The values may have changed while the program stands still: forgets them all, and the views ask again.
@(private)
reload_values :: proc(d: ^Debug) {
	d.epoch += 1
	for s in d.sessions do for t in s.threads do for f in t.frames do expression_forget(f.scopes)
	changed(d, {.Variables, .Memory})
}

// The scopes of a frame. They load by themselves.
@(private)
frame_scopes :: proc(f: ^Frame) -> ^Expression {
	if f.scopes == nil {
		f.scopes = expression_create(f.thread.session.d, .Root, "", f.thread.session.handle, "scopes")
		f.scopes.frame = f.handle
	}
	expression_load(f.scopes)
	return f.scopes
}

// The scopes that a place in the source can see: the narrowest first, without the expensive ones. In the temp allocator.
@(private)
frame_scopes_at :: proc(f: ^Frame, range: ec.Range) -> []^Expression {
	root := frame_scopes(f)
	cheap := make([dynamic]^Expression, context.temp_allocator)
	inside := make([dynamic]^Expression, context.temp_allocator)
	for s in root.children do if s.kind == .Scope && !s.expensive {
		append(&cheap, s)
		if r, ok := s.range.?; ok && ec.range_contains_range(r, range) do append(&inside, s)
	}
	if len(inside) == 0 do return cheap[:]
	for i in 1 ..< len(inside) {
		for j := i; j > 0; j -= 1 {
			a, b := inside[j].range.?, inside[j - 1].range.?
			if a.end_line_number - a.start_line_number >= b.end_line_number - b.start_line_number do break
			inside[j], inside[j - 1] = inside[j - 1], inside[j]
		}
	}
	return inside[:]
}

// The place where a variable or the function behind its value is defined.
@(private)
expression_go_to :: proc(e: ^Expression, reference: int) {
	s := get_session(e.session)
	if s == nil || reference == 0 do return
	ask(s, dap.LOCATIONS, dap.Locations_Arguments{location_reference = reference}, to_data(s.handle), proc(data: rawptr, body: ^dap.Locations_Response_Body, err: base.Error) {
		s := get_session(to_handle(data))
		if s == nil do return
		if err != nil {
			wb.sh_report(s.d.w, err)
			return
		}
		source := session_source(s, body.source)
		column := maybe_int(body.column, 1)
		open_source(s.d, source, ec.Range{body.line, column, maybe_int(body.end_line, body.line), maybe_int(body.end_column, column)}, {})
	})
}

// ---- What a value looks like

@(private)
Value_Style :: enum u8 {
	Plain,
	Unavailable,
	Error,
	Boolean,
	Number,
	String,
}

@(private)
value_style :: proc(e: ^Expression) -> Value_Style {
	if !e.available && e.kind != .Scope do return .Unavailable if e.value == NOT_AVAILABLE || e.kind == .Watch else .Error
	return text_style(e.value, e.type)
}

@(private)
text_style :: proc(value, type: string) -> Value_Style {
	switch type {
	case "number", "bigint": return .Number
	case "boolean", "bool": return .Boolean
	case "string": return .String
	}
	v := strings.trim_space(value)
	if v == "true" || v == "false" || v == "True" || v == "False" do return .Boolean
	if v == "" do return .Plain
	if v[0] == '"' || v[0] == '\'' do return .String
	rest := v[1:] if v[0] == '-' || v[0] == '+' else v
	if rest != "" && rest[0] >= '0' && rest[0] <= '9' {
		for c in transmute([]u8)rest {
			switch c {
			case '0' ..= '9', '.', 'x', 'X', '_', 'a' ..= 'f', 'A' ..= 'F', '+', '-', 'n':
			case: return .Plain
			}
		}
		return .Number
	}
	return .Plain
}

@(private)
VALUE_CLASSES := [Value_Style]string {
	.Plain       = "",
	.Unavailable = " unavailable",
	.Error       = " error",
	.Boolean     = " boolean",
	.Number      = " number",
	.String      = " string",
}
