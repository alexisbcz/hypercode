// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/{common/debugModel,common/debugStorage,browser/debugService}.ts
// and the texts of browser/breakpointsView.ts (MIT).
// Breakpoints of a window. They belong to the workspace and outlive the sessions; what a session says about one is kept beside it.
package wb_debug

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dap"
import "hc:platform"
import wb "hc:workbench"

Breakpoint_Kind :: enum u8 {
	Source,
	Function,
	Data,
	Exception,
	Instruction,
}

// What an adapter answered.
@(private)
Verdict :: struct {
	session:       Handle,
	id:            Maybe(int), // of the adapter
	verified:      bool,
	message:       string, // owned
	line, column:  int, // 0 = not told
	uri:           string, // where it really is; owned, "" = not told
	reference:     string, // instruction; owned
	offset:        int,
	supported:     bool, // the adapter knows this kind of breakpoint
}

@(private)
Breakpoint :: struct {
	id:            string, // all strings are owned
	kind:          Breakpoint_Kind,
	enabled:       bool,
	condition, hit_condition, log_message: string,
	mode, mode_label: string,

	// Source
	uri:           base.Uri,
	key:           string, // the uri as text
	line, column:  int, // column 0 = the whole line
	triggered_by:  string, // id of the breakpoint that must be hit first
	triggered_in:  [dynamic]Handle, // sessions where that happened
	adapter_data:  base.Js_Value,
	temporary:     bool, // of "Run to Cursor"

	name:          string, // of a function; the description of a data breakpoint; the label of an exception filter
	// Data
	data_id:       string,
	address:       string, // in place of data_id
	bytes:         int,
	access:        dap.Data_Breakpoint_Access_Type,
	can_persist:   bool,
	address_ids:   map[Handle]string, // the data id of an address in a session; owned
	// Exception
	filter, description, condition_description: string,
	supports_condition: bool,
	fallback:      bool, // of the last session: shown while none runs
	supported_in:  [dynamic]Handle,
	// Instruction
	reference:     string,
	offset:        int,
	resolved:      u64, // the address

	verdicts:      [dynamic]Verdict,
}

@(private)
Breakpoint_Mode :: struct {
	mode, label, description: string, // owned
	applies_to:               []string, // owned
	type:                     string, // of the first adapter that has it; owned
}

@(private)
breakpoint_create :: proc(kind: Breakpoint_Kind, id := "") -> ^Breakpoint {
	b := wb.sh_new(Breakpoint)
	b.kind, b.enabled = kind, true
	b.id = wb.sh_clone(id if id != "" else base.generate_uuid(context.temp_allocator))
	h := heap()
	b.triggered_in.allocator, b.supported_in.allocator, b.verdicts.allocator, b.address_ids.allocator = h, h, h, h
	b.can_persist = kind != .Instruction
	b.access = .Write
	return b
}

@(private = "file")
verdict_clear :: proc(v: ^Verdict) {
	wb.sh_drop(v.message)
	wb.sh_drop(v.uri)
	wb.sh_drop(v.reference)
	v^ = {}
}

@(private)
breakpoint_destroy :: proc(b: ^Breakpoint) {
	h := heap()
	for s in ([?]string{b.id, b.condition, b.hit_condition, b.log_message, b.mode, b.mode_label, b.key, b.triggered_by, b.name, b.data_id, b.address, b.filter, b.description, b.condition_description, b.reference}) do delete(s, h)
	base.uri_destroy(b.uri, h)
	base.js_value_destroy(b.adapter_data, h)
	for _, v in b.address_ids do delete(v, h)
	delete(b.address_ids)
	for &v in b.verdicts do verdict_clear(&v)
	delete(b.verdicts)
	delete(b.triggered_in)
	delete(b.supported_in)
	free(b, h)
}

@(private)
breakpoint_by_id :: proc(d: ^Debug, id: string) -> ^Breakpoint {
	if id == "" do return nil
	for b in d.breakpoints do if b.id == id do return b
	return nil
}

@(private)
breakpoint_set_uri :: proc(b: ^Breakpoint, uri: base.Uri) {
	h := heap()
	copied := base.uri_clone(uri, h)
	base.uri_destroy(b.uri, h)
	b.uri = copied
	wb.sh_assign(&b.key, uri_key(b.uri))
}

// ---- What the sessions say

// The answer that counts: that of the only session, or the one that all sessions with a verified breakpoint agree on. nil = none.
@(private)
breakpoint_verdict :: proc(b: ^Breakpoint) -> ^Verdict {
	first: ^Verdict
	for &v in b.verdicts do if v.verified {
		if first == nil do first = &v
		else if first.line != v.line || first.column != v.column do return nil
	}
	if first == nil && len(b.verdicts) > 0 do return &b.verdicts[0]
	return first
}

@(private)
breakpoint_verdict_in :: proc(b: ^Breakpoint, session: Handle) -> ^Verdict {
	for &v in b.verdicts do if v.session == session do return &v
	return nil
}

@(private = "file")
file_is_dirty :: proc(d: ^Debug, b: ^Breakpoint) -> bool {
	files := wb.editors_of(d.w).files
	f := wb.text_files_get(files, b.uri) if files != nil else nil
	return f != nil && f.dirty
}

@(private)
breakpoint_verified :: proc(d: ^Debug, b: ^Breakpoint) -> bool {
	v := breakpoint_verdict(b)
	if v == nil do return true
	return v.verified && !(b.kind == .Source && file_is_dirty(d, b))
}

@(private)
breakpoint_message :: proc(d: ^Debug, b: ^Breakpoint) -> string {
	if b.kind == .Source && file_is_dirty(d, b) do return "Unverified breakpoint. File is modified, please restart debug session."
	v := breakpoint_verdict(b)
	return clipped(v.message, 1024) if v != nil else ""
}

@(private)
breakpoint_supported :: proc(b: ^Breakpoint) -> bool {
	v := breakpoint_verdict(b)
	return v == nil || v.supported
}

// Where the breakpoint shows: the adapter may have moved it to the next line with code.
@(private)
breakpoint_place :: proc(d: ^Debug, b: ^Breakpoint) -> (line, column: int) {
	line, column = b.line, b.column
	if v := breakpoint_verdict(b); v != nil && breakpoint_verified(d, b) {
		if v.line > 0 do line = v.line
		if v.column > 0 do column = v.column
	}
	return
}

@(private)
breakpoint_shown_key :: proc(d: ^Debug, b: ^Breakpoint) -> string {
	if v := breakpoint_verdict(b); v != nil && v.uri != "" && breakpoint_verified(d, b) do return v.uri
	return b.key
}

@(private)
breakpoint_pending :: proc(b: ^Breakpoint) -> bool {return b.triggered_by != "" && len(b.verdicts) == 0}

@(private)
breakpoints_at :: proc(d: ^Debug, key: string, line: int, column := 0) -> []^Breakpoint {
	out := make([dynamic]^Breakpoint, context.temp_allocator)
	for b in d.breakpoints do if b.kind == .Source && breakpoint_shown_key(d, b) == key {
		l, c := breakpoint_place(d, b)
		if l == line && (column == 0 || c == column) do append(&out, b)
	}
	return out[:]
}

@(private)
breakpoint_kind_supported :: proc(b: ^Breakpoint, caps: ^dap.Capabilities) -> bool {
	switch b.kind {
	case .Source:
		return !(b.log_message != "" && !caps.supports_log_points) && !(b.condition != "" && !caps.supports_conditional_breakpoints) &&
			!(b.hit_condition != "" && !caps.supports_hit_conditional_breakpoints)
	case .Function: return caps.supports_function_breakpoints
	case .Data: return caps.supports_data_breakpoints
	case .Instruction: return caps.supports_instruction_breakpoints
	case .Exception: return true
	}
	return true
}

// Keeps the answer of a session. `body` nil removes it.
@(private)
breakpoint_set_verdict :: proc(b: ^Breakpoint, s: ^Session, body: ^dap.Breakpoint) {
	at := -1
	for v, i in b.verdicts do if v.session == s.handle do at = i
	if body == nil {
		if at >= 0 {
			verdict_clear(&b.verdicts[at])
			ordered_remove(&b.verdicts, at)
		}
		return
	}
	if at < 0 {
		append(&b.verdicts, Verdict{})
		at = len(b.verdicts) - 1
	}
	v := &b.verdicts[at]
	verdict_clear(v)
	v.session, v.id, v.verified = s.handle, body.id, body.verified
	v.message = wb.sh_clone(body.message)
	v.line, v.column, v.offset = maybe_int(body.line), maybe_int(body.column), maybe_int(body.offset)
	v.reference = wb.sh_clone(body.instruction_reference)
	v.supported = breakpoint_kind_supported(b, &s.caps)
	if source, ok := body.source.?; ok {
		v.uri = wb.sh_clone(uri_key(source_uri(source, s.id)))
		if b.adapter_data == nil && source.adapter_data != nil do b.adapter_data = base.js_value_clone(source.adapter_data, heap())
	}
}

@(private)
breakpoints_forget_session :: proc(d: ^Debug, s: ^Session) {
	for b in d.breakpoints {
		breakpoint_set_verdict(b, s, nil)
		for h, i in b.triggered_in do if h == s.handle {
			unordered_remove(&b.triggered_in, i)
			break
		}
		if id, ok := b.address_ids[s.handle]; ok {
			delete(id, heap())
			delete_key(&b.address_ids, s.handle)
		}
	}
	changed(d, {.Breakpoints})
}

// ---- Icons and texts

@(private)
BREAKPOINT_ICONS := [Breakpoint_Kind][3]base.Theme_Icon { // enabled, disabled, not verified
	.Source      = {base.CODICON_DEBUG_BREAKPOINT, base.CODICON_DEBUG_BREAKPOINT_DISABLED, base.CODICON_DEBUG_BREAKPOINT_UNVERIFIED},
	.Function    = {base.CODICON_DEBUG_BREAKPOINT_FUNCTION, base.CODICON_DEBUG_BREAKPOINT_FUNCTION_DISABLED, base.CODICON_DEBUG_BREAKPOINT_FUNCTION_UNVERIFIED},
	.Data        = {base.CODICON_DEBUG_BREAKPOINT_DATA, base.CODICON_DEBUG_BREAKPOINT_DATA_DISABLED, base.CODICON_DEBUG_BREAKPOINT_DATA_UNVERIFIED},
	.Exception   = {base.CODICON_DEBUG_BREAKPOINT, base.CODICON_DEBUG_BREAKPOINT_DISABLED, base.CODICON_DEBUG_BREAKPOINT_UNVERIFIED},
	.Instruction = {base.CODICON_DEBUG_BREAKPOINT, base.CODICON_DEBUG_BREAKPOINT_DISABLED, base.CODICON_DEBUG_BREAKPOINT_UNVERIFIED},
}

// The icon and the lines of the hover. The message can have text of the adapter: show it as plain text only.
@(private)
breakpoint_look :: proc(d: ^Debug, b: ^Breakpoint) -> (icon: base.Theme_Icon, message: string) {
	state := debug_state(d)
	active := state == .Running || state == .Stopped
	icons := BREAKPOINT_ICONS[b.kind]
	is_log := b.log_message != ""
	if is_log do icons = {base.CODICON_DEBUG_BREAKPOINT_LOG, base.CODICON_DEBUG_BREAKPOINT_LOG_DISABLED, base.CODICON_DEBUG_BREAKPOINT_LOG_UNVERIFIED}
	if !b.enabled || !d.activated do return icons[1], "Disabled Logpoint" if is_log else "Disabled Breakpoint"
	if active && b.kind == .Source && breakpoint_pending(b) do return base.CODICON_DEBUG_BREAKPOINT_PENDING, ""
	said := breakpoint_message(d, b)
	if active && !breakpoint_verified(d, b) {
		if said != "" do return icons[2], said
		return icons[2], "Unverified Logpoint" if is_log else "Unverified Breakpoint"
	}
	lines := make([dynamic]string, context.temp_allocator)
	supported := breakpoint_supported(b)
	switch b.kind {
	case .Data:
		if !supported do return icons[2], "Data breakpoints not supported by this debug type"
		return icons[0], said if said != "" else "Data Breakpoint"
	case .Function:
		if !supported do return icons[2], "Function breakpoints not supported by this debug type"
		append(&lines, said if said != "" else "Function Breakpoint")
	case .Instruction:
		if !supported do return icons[2], "Instruction breakpoints not supported by this debug type"
		if said != "" do append(&lines, said)
		else do append(&lines, fmt.tprintf("Instruction breakpoint at address %s", b.reference) if b.reference != "" else "Instruction breakpoint")
	case .Exception:
		return icons[0], b.description if b.description != "" else b.name
	case .Source:
		trigger := breakpoint_by_id(d, b.triggered_by)
		if !is_log && b.condition == "" && b.hit_condition == "" && trigger == nil {
			return icons[0], said if said != "" else relative_label(d.w, b.uri)
		}
		if !is_log do icons[0] = base.CODICON_DEBUG_BREAKPOINT_CONDITIONAL
		if !supported {
			icons[0] = base.CODICON_DEBUG_BREAKPOINT_UNSUPPORTED
			append(&lines, "Breakpoints of this type are not supported by the debugger")
		}
		if is_log do append(&lines, fmt.tprintf("Log Message: %s", b.log_message))
		if b.condition != "" do append(&lines, fmt.tprintf("Condition: %s", b.condition))
		if b.hit_condition != "" do append(&lines, fmt.tprintf("Hit Count: %s", b.hit_condition))
		if trigger != nil do append(&lines, fmt.tprintf("Hit after breakpoint: %s: %d", relative_label(d.w, trigger.uri), trigger.line))
		if said != "" do append(&lines, said)
		return icons[0], strings.join(lines[:], "\n", context.temp_allocator)
	}
	if b.condition != "" do append(&lines, fmt.tprintf("Condition: %s", b.condition))
	if b.hit_condition != "" do append(&lines, fmt.tprintf("Hit Count: %s", b.hit_condition))
	return icons[0], strings.join(lines[:], "\n", context.temp_allocator)
}

// ---- Changes

Breakpoint_Data :: struct {
	line, column:  int, // column 0 = the whole line
	disabled:      bool,
	condition, hit_condition, log_message: string,
	mode, mode_label: string,
	triggered_by:  string,
}

@(private = "file")
sort_breakpoints :: proc(d: ^Debug) {
	slice.stable_sort_by(d.breakpoints[:], proc(a, b: ^Breakpoint) -> bool {
		if a.kind != b.kind do return a.kind < b.kind
		if a.kind != .Source do return false
		if a.key != b.key {
			x, y := base_name(a.uri), base_name(b.uri)
			return x < y if x != y else a.key < b.key
		}
		if a.line != b.line do return a.line < b.line
		return a.column < b.column
	})
	// Of two at one place the first stays
	for i := 1; i < len(d.breakpoints); {
		a, b := d.breakpoints[i - 1], d.breakpoints[i]
		if a.kind == .Source && b.kind == .Source && a.key == b.key && a.line == b.line && a.column == b.column {
			ordered_remove(&d.breakpoints, i)
			breakpoint_destroy(b)
		} else do i += 1
	}
}

@(private)
breakpoints_changed :: proc(d: ^Debug, save := true) {
	if save do breakpoints_save(d)
	update_breakpoint_keys(d)
	changed(d, {.Breakpoints})
}

@(private)
breakpoint_add :: proc(d: ^Debug, uri: base.Uri, data: Breakpoint_Data) {
	b := breakpoint_create(.Source)
	breakpoint_set_uri(b, uri)
	b.line, b.column, b.enabled = data.line, data.column, !data.disabled
	b.condition, b.hit_condition, b.log_message = wb.sh_clone(data.condition), wb.sh_clone(data.hit_condition), wb.sh_clone(data.log_message)
	b.mode, b.mode_label, b.triggered_by = wb.sh_clone(data.mode), wb.sh_clone(data.mode_label), wb.sh_clone(data.triggered_by)
	append(&d.breakpoints, b)
	d.activated = true
	key := strings.clone(b.key, context.temp_allocator)
	sort_breakpoints(d)
	breakpoints_changed(d)
	send_source_breakpoints(d, key)
}

@(private)
breakpoint_update :: proc(d: ^Debug, b: ^Breakpoint, data: Breakpoint_Data) {
	b.line, b.column = data.line, data.column
	wb.sh_assign(&b.condition, data.condition)
	wb.sh_assign(&b.hit_condition, data.hit_condition)
	wb.sh_assign(&b.log_message, data.log_message)
	wb.sh_assign(&b.mode, data.mode)
	wb.sh_assign(&b.mode_label, data.mode_label)
	if b.triggered_by != data.triggered_by {
		wb.sh_assign(&b.triggered_by, data.triggered_by)
		clear(&b.triggered_in)
	}
	kind, key := b.kind, strings.clone(b.key, context.temp_allocator)
	sort_breakpoints(d)
	breakpoints_changed(d)
	send_kind(d, kind, key)
}

// The place moved with the text. The adapter learns of it when the file is saved.
@(private)
breakpoints_moved :: proc(d: ^Debug, key: string) {
	sort_breakpoints(d)
	breakpoints_changed(d)
	if key not_in d.send_on_save do d.send_on_save[wb.sh_clone(key)] = {}
}

@(private)
send_kind :: proc(d: ^Debug, kind: Breakpoint_Kind, key := "") {
	if kind == .Source {
		send_source_breakpoints(d, key)
		return
	}
	for s in live_sessions(d) do session_send_breakpoints(s, kind)
}

@(private)
send_source_breakpoints :: proc(d: ^Debug, key: string, modified := false) {
	for s in live_sessions(d) do session_send_source_breakpoints(s, key, modified)
}

@(private)
send_all_breakpoints :: proc(d: ^Debug) {
	for s in live_sessions(d) do session_send_all_breakpoints(s, nil, nil)
}

// Removes breakpoints. The list is borrowed; its entries die.
@(private)
breakpoints_remove :: proc(d: ^Debug, list: []^Breakpoint) {
	if len(list) == 0 do return
	kinds: bit_set[Breakpoint_Kind]
	keys := make([dynamic]string, context.temp_allocator)
	for b in list {
		at, found := slice.linear_search(d.breakpoints[:], b)
		if !found do continue
		kinds += {b.kind}
		if b.kind == .Source && !contains_string(keys[:], b.key) do append(&keys, strings.clone(b.key, context.temp_allocator))
		ordered_remove(&d.breakpoints, at)
		// The others do not wait for it any longer
		for other in d.breakpoints do if other.triggered_by == b.id {
			wb.sh_assign(&other.triggered_by, "")
			if !contains_string(keys[:], other.key) do append(&keys, strings.clone(other.key, context.temp_allocator))
		}
		breakpoint_destroy(b)
	}
	breakpoints_changed(d)
	for key in keys do send_source_breakpoints(d, key)
	for kind in kinds do if kind != .Source do send_kind(d, kind)
}

@(private)
breakpoints_of_kinds :: proc(d: ^Debug, kinds: bit_set[Breakpoint_Kind]) -> []^Breakpoint {
	out := make([dynamic]^Breakpoint, context.temp_allocator)
	for b in d.breakpoints do if b.kind in kinds && !b.temporary do append(&out, b)
	return out[:]
}

@(private)
breakpoint_enable :: proc(d: ^Debug, b: ^Breakpoint, enabled: bool) {
	b.enabled = enabled
	if enabled do d.activated = true
	kind, key := b.kind, strings.clone(b.key, context.temp_allocator)
	breakpoints_changed(d)
	send_kind(d, kind, key)
}

// Every breakpoint except the exception filters.
@(private)
breakpoints_enable_all :: proc(d: ^Debug, enabled: bool) {
	for b in d.breakpoints do if b.kind != .Exception do b.enabled = enabled
	if enabled do d.activated = true
	breakpoints_changed(d)
	send_all_breakpoints(d)
}

@(private)
breakpoints_activate :: proc(d: ^Debug, activated: bool) {
	d.activated = activated
	breakpoints_changed(d)
	send_all_breakpoints(d)
}

@(private)
breakpoint_add_function :: proc(d: ^Debug, name: string, condition := "", hit_condition := "") {
	b := breakpoint_create(.Function)
	b.name, b.condition, b.hit_condition = wb.sh_clone(name), wb.sh_clone(condition), wb.sh_clone(hit_condition)
	append(&d.breakpoints, b)
	sort_breakpoints(d)
	breakpoints_changed(d)
	send_kind(d, .Function)
}

@(private)
Data_Target :: struct {
	description:    string,
	data_id:        string, // or
	address:        string,
	bytes:          int,
	can_persist:    bool,
	access:         dap.Data_Breakpoint_Access_Type,
}

@(private)
breakpoint_add_data :: proc(d: ^Debug, target: Data_Target) {
	b := breakpoint_create(.Data)
	b.name, b.data_id, b.address = wb.sh_clone(target.description), wb.sh_clone(target.data_id), wb.sh_clone(target.address)
	b.bytes, b.can_persist, b.access = target.bytes, target.can_persist, target.access
	append(&d.breakpoints, b)
	sort_breakpoints(d)
	breakpoints_changed(d)
	send_kind(d, .Data)
}

@(private)
breakpoint_toggle_instruction :: proc(d: ^Debug, reference: string, offset: int, address: u64, condition := "", hit_condition := "") {
	for b in d.breakpoints do if b.kind == .Instruction && b.resolved == address {
		breakpoints_remove(d, {b})
		return
	}
	b := breakpoint_create(.Instruction)
	b.reference, b.offset, b.resolved = wb.sh_clone(reference), offset, address
	b.condition, b.hit_condition = wb.sh_clone(condition), wb.sh_clone(hit_condition)
	append(&d.breakpoints, b)
	sort_breakpoints(d)
	breakpoints_changed(d)
	send_kind(d, .Instruction)
}

// ---- Exceptions

// The filters that show now: of the focused session, or of the last one when none runs.
@(private)
exception_shown :: proc(d: ^Debug, b: ^Breakpoint) -> bool {
	s := focused_session(d)
	if s == nil || session_state(s) == .Inactive do return b.fallback
	return slice.contains(b.supported_in[:], s.handle)
}

@(private)
exceptions_register :: proc(d: ^Debug, s: ^Session, filters: []dap.Exception_Breakpoints_Filter) {
	for f in filters {
		found: ^Breakpoint
		for b in d.breakpoints {
			if b.kind == .Exception && b.filter == f.filter && b.name == f.label && b.supports_condition == f.supports_condition && b.condition_description == f.condition_description && b.description == f.description do found = b
		}
		if found == nil {
			found = breakpoint_create(.Exception)
			found.enabled, found.supports_condition = f.default, f.supports_condition
			found.filter, found.name = wb.sh_clone(f.filter), wb.sh_clone(f.label)
			found.description, found.condition_description = wb.sh_clone(f.description), wb.sh_clone(f.condition_description)
			append(&d.breakpoints, found)
		}
		if !slice.contains(found.supported_in[:], s.handle) do append(&found.supported_in, s.handle)
	}
	for b in d.breakpoints do if b.kind == .Exception do b.fallback = slice.contains(b.supported_in[:], s.handle)
	sort_breakpoints(d)
	breakpoints_changed(d)
}

@(private)
exceptions_forget :: proc(d: ^Debug, s: ^Session) {
	for b in d.breakpoints do for h, i in b.supported_in do if h == s.handle {
		unordered_remove(&b.supported_in, i)
		break
	}
}

@(private)
modes_register :: proc(d: ^Debug, type: string, modes: []dap.Breakpoint_Mode) {
	h := heap()
	next: for m in modes {
		clash := false
		for &known in d.modes {
			if known.mode == m.mode && known.label == m.label do continue next
			if known.label == m.label {
				clash = true
				label := fmt.aprintf("%s (%s)", known.label, known.type, allocator = h)
				delete(known.label, h)
				known.label = label
			}
		}
		out := Breakpoint_Mode{mode = wb.sh_clone(m.mode), description = wb.sh_clone(m.description), type = wb.sh_clone(type)}
		out.label = fmt.aprintf("%s (%s)", m.label, type, allocator = h) if clash else wb.sh_clone(m.label)
		out.applies_to = make([]string, len(m.applies_to), h)
		for a, i in m.applies_to do out.applies_to[i] = wb.sh_clone(a)
		append(&d.modes, out)
	}
}

@(private)
modes_for :: proc(d: ^Debug, kind: Breakpoint_Kind) -> []Breakpoint_Mode {
	name := "source" if kind == .Source else "exception" if kind == .Exception else "data" if kind == .Data else "instruction"
	out := make([dynamic]Breakpoint_Mode, context.temp_allocator)
	for m in d.modes do if contains_string(m.applies_to, name) do append(&out, m)
	return out[:]
}

// ---- Protocol

@(private)
to_source_breakpoint :: proc(b: ^Breakpoint) -> dap.Source_Breakpoint {
	return {line = b.line, column = b.column if b.column > 0 else nil, condition = b.condition, hit_condition = b.hit_condition, log_message = b.log_message, mode = b.mode}
}

// ---- Storage

@(private = "file")
KEY :: "debug.breakpoints"
@(private = "file")
KEY_ACTIVATED :: "debug.breakpointactivated"

@(private = "file")
breakpoint_to_js :: proc(b: ^Breakpoint) -> ^base.Js_Object {
	a := context.temp_allocator
	o := base.js_object_create(a)
	put :: proc(o: ^base.Js_Object, key, value: string) {if value != "" do base.js_object_set(o, key, value)}
	base.js_object_set(o, "kind", fmt.tprint(b.kind))
	base.js_object_set(o, "enabled", b.enabled)
	put(o, "id", b.id)
	put(o, "condition", b.condition)
	put(o, "hitCondition", b.hit_condition)
	put(o, "logMessage", b.log_message)
	put(o, "mode", b.mode)
	put(o, "modeLabel", b.mode_label)
	put(o, "name", b.name)
	switch b.kind {
	case .Source:
		put(o, "uri", b.key)
		put(o, "triggeredBy", b.triggered_by)
		base.js_object_set(o, "lineNumber", f64(b.line))
		if b.column > 0 do base.js_object_set(o, "column", f64(b.column))
		if b.adapter_data != nil do base.js_object_set(o, "adapterData", b.adapter_data)
	case .Data:
		put(o, "dataId", b.data_id)
		put(o, "address", b.address)
		base.js_object_set(o, "bytes", f64(b.bytes))
		base.js_object_set(o, "accessType", f64(int(b.access)))
	case .Exception:
		put(o, "filter", b.filter)
		put(o, "description", b.description)
		put(o, "conditionDescription", b.condition_description)
		base.js_object_set(o, "supportsCondition", b.supports_condition)
		base.js_object_set(o, "fallback", b.fallback)
	case .Function, .Instruction:
	}
	return o
}

@(private)
breakpoints_save :: proc(d: ^Debug) {
	list := base.js_array_create(context.temp_allocator)
	for b in d.breakpoints do if b.can_persist && !b.temporary do append(&list.items, base.Js_Value(breakpoint_to_js(b)))
	s := d.w.services.storage
	if len(list.items) > 0 do platform.storage_service_store(s, KEY, list, .Workspace, .Machine)
	else do platform.storage_service_remove(s, KEY, .Workspace)
	platform.storage_service_store(s, KEY_ACTIVATED, d.activated, .Workspace, .Machine)
}

@(private)
breakpoints_load :: proc(d: ^Debug) {
	s := d.w.services.storage
	d.activated = platform.storage_service_get_boolean(s, KEY_ACTIVATED, .Workspace, true)
	stored, ok := platform.storage_service_get_object(s, KEY, .Workspace, context.temp_allocator).(^base.Js_Array)
	if !ok do return
	h := heap()
	for item in stored.items {
		o := item.(^base.Js_Object) or_continue
		kind: Breakpoint_Kind
		switch js_text(o, "kind") {
		case "Source": kind = .Source
		case "Function": kind = .Function
		case "Data": kind = .Data
		case "Exception": kind = .Exception
		case: continue
		}
		b := breakpoint_create(kind, js_text(o, "id"))
		b.enabled = js_flag(o, "enabled", true)
		b.condition, b.hit_condition, b.log_message = wb.sh_clone(js_text(o, "condition")), wb.sh_clone(js_text(o, "hitCondition")), wb.sh_clone(js_text(o, "logMessage"))
		b.mode, b.mode_label, b.name = wb.sh_clone(js_text(o, "mode")), wb.sh_clone(js_text(o, "modeLabel")), wb.sh_clone(js_text(o, "name"))
		valid := true
		switch kind {
		case .Source:
			uri, parsed := base.uri_parse(js_text(o, "uri"), allocator = context.temp_allocator)
			b.line, b.column = js_int(o, "lineNumber"), js_int(o, "column")
			valid = parsed && uri.scheme != "" && b.line > 0
			if valid do breakpoint_set_uri(b, uri)
			b.triggered_by = wb.sh_clone(js_text(o, "triggeredBy"))
			b.adapter_data = base.js_value_clone(base.js_object_get(o, "adapterData"), h)
		case .Data:
			b.data_id, b.address, b.bytes = wb.sh_clone(js_text(o, "dataId")), wb.sh_clone(js_text(o, "address")), js_int(o, "bytes")
			if n := js_int(o, "accessType"); n >= 0 && n <= int(max(dap.Data_Breakpoint_Access_Type)) do b.access = dap.Data_Breakpoint_Access_Type(n)
			valid = b.data_id != "" || b.address != ""
		case .Exception:
			b.filter, b.description = wb.sh_clone(js_text(o, "filter")), wb.sh_clone(js_text(o, "description"))
			b.condition_description = wb.sh_clone(js_text(o, "conditionDescription"))
			b.supports_condition, b.fallback = js_flag(o, "supportsCondition"), js_flag(o, "fallback")
			valid = b.filter != ""
		case .Function: valid = b.name != ""
		case .Instruction: valid = false
		}
		if valid do append(&d.breakpoints, b)
		else do breakpoint_destroy(b)
	}
	sort_breakpoints(d)
}

// ---- Files that move

@(private)
breakpoints_listen :: proc(d: ^Debug) {
	files := d.w.services.files
	if files == nil do return
	base.store_add(&d.store, base.subscribe(&files.on_did_files_change, d, proc(data: rawptr, e: ^platform.File_Changes_Event) {
		d := (^Debug)(data)
		gone := make([dynamic]^Breakpoint, context.temp_allocator)
		for b in d.breakpoints do if b.kind == .Source && platform.file_changes_event_contains(e, b.uri, {.Deleted}) do append(&gone, b)
		breakpoints_remove(d, gone[:])
		saved := make([dynamic]string, context.temp_allocator)
		for key in d.send_on_save {
			uri := base.uri_parse(key, allocator = context.temp_allocator)
			if platform.file_changes_event_contains(e, uri, {.Updated}) do append(&saved, key)
		}
		for key in saved {
			delete_key(&d.send_on_save, key)
			send_source_breakpoints(d, key, true)
			delete(key, heap())
		}
	}))
	base.store_add(&d.store, base.subscribe(&files.on_did_run_operation, d, proc(data: rawptr, e: platform.File_Operation_Event) {
		d := (^Debug)(data)
		if e.operation != .Move || e.target == nil do return
		moved := false
		from, to := uri_key(e.resource), e.target.resource
		for b in d.breakpoints do if b.kind == .Source {
			if b.key == from do breakpoint_set_uri(b, to)
			else if strings.has_prefix(b.key, from) && b.key[len(from)] == '/' {
				rest := b.uri.path[len(e.resource.path):]
				breakpoint_set_uri(b, base.uri_with(to, {path = strings.concatenate({to.path, rest}, context.temp_allocator)}, context.temp_allocator))
			} else do continue
			moved = true
		}
		if !moved do return
		sort_breakpoints(d)
		breakpoints_changed(d)
		send_all_breakpoints(d)
	}))
}
