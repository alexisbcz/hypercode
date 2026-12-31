// Ported from vscode/src/vs/base/common/cancellation.ts (MIT)
package base

// nil is CancellationToken.None. Valid while its source lives; cancellation_token_retain keeps it longer.
Cancellation_Token :: ^Cancellation_Token_State

Cancellation_Token_State :: struct {
	refs:         int, // 0 = static
	is_cancelled: bool,
	emitter:      Emitter(struct{}),
}

@(private = "file")
cancelled_state := Cancellation_Token_State{is_cancelled = true}

cancellation_token_cancelled :: proc() -> Cancellation_Token {
	return &cancelled_state
}

cancellation_token_is_cancellation_requested :: proc(t: Cancellation_Token) -> bool {
	return t != nil && t.is_cancelled
}

// Fires at most once. A listener added after cancellation is called from a timeout.
cancellation_token_on_cancellation_requested :: proc(t: Cancellation_Token, data: rawptr, call: proc(data: rawptr, _: struct{})) -> Disposable {
	Late :: struct {
		data: rawptr,
		call: proc(data: rawptr, _: struct{}),
		timer: Timer,
	}
	if t == nil do return {}
	if !t.is_cancelled do return subscribe(&t.emitter, data, call)
	late := new(Late, async_heap())
	late^ = {data = data, call = call}
	late.timer = set_timeout(0, late, proc(data: rawptr) {
		self := cast(^Late)data
		self.call(self.data, struct{}{})
	})
	return to_disposable(late, proc(data: rawptr) {
		self := cast(^Late)data
		clear_timeout(self.timer)
		free(self, async_heap())
	})
}

cancellation_token_retain :: proc(t: Cancellation_Token) -> Cancellation_Token {
	if t != nil && t.refs > 0 do t.refs += 1
	return t
}

cancellation_token_release :: proc(t: Cancellation_Token) {
	if t == nil || t.refs == 0 do return
	t.refs -= 1
	if t.refs > 0 do return
	emitter_destroy(&t.emitter)
	free(t, async_heap())
}

Cancellation_Token_Source :: struct {
	token:           Cancellation_Token,
	parent_listener: Disposable,
}

// Cancelled together with `parent`. Owned by the caller.
cancellation_token_source_create :: proc(parent: Cancellation_Token = nil) -> ^Cancellation_Token_Source {
	s := new(Cancellation_Token_Source, async_heap())
	s.token = new(Cancellation_Token_State, async_heap())
	s.token.refs = 1
	s.parent_listener = cancellation_token_on_cancellation_requested(parent, s, proc(data: rawptr, _: struct{}) {
		cancellation_token_source_cancel(cast(^Cancellation_Token_Source)data)
	})
	return s
}

// Borrowed from the source.
cancellation_token_source_token :: proc(s: ^Cancellation_Token_Source) -> Cancellation_Token {
	return s.token
}

// Listeners may destroy the source.
cancellation_token_source_cancel :: proc(s: ^Cancellation_Token_Source) {
	t := s.token
	if t.is_cancelled do return
	t.is_cancelled = true
	cancellation_token_retain(t)
	fire(&t.emitter, struct{}{})
	emitter_destroy(&t.emitter)
	cancellation_token_release(t)
}

// Without `cancel`, pending listeners are never called. nil is allowed.
cancellation_token_source_destroy :: proc(s: ^Cancellation_Token_Source, cancel := false) {
	if s == nil do return
	dispose(&s.parent_listener)
	if cancel do cancellation_token_source_cancel(s)
	t := s.token
	free(s, async_heap())
	emitter_destroy(&t.emitter)
	cancellation_token_release(t)
}
