// Ported from vscode/src/vs/editor/common/viewModelEventDispatcher.ts (MIT)
//
// The wrappers that upstream has around model events (ModelContentChangedEvent, ...) are gone: the union holds the events
// themselves. `ViewZonesChangedEvent` is Outgoing_View_Zones_Changed_Event, because viewEvents.ts has one of the same name.
package editor_common

import "base:runtime"
import "core:slice"
import "hc:base"

// Queues the events of a view model, so that listeners never see a half-updated state. View events go to the view parts, outgoing
// events to the users of the editor. Everything that is emitted is copied.
View_Model_Event_Dispatcher :: struct {
	on_event:                      base.Emitter(Outgoing_View_Model_Event), // the event is borrowed for the duration of the call
	event_handlers:                [dynamic]^View_Event_Handler, // borrowed
	view_event_queue:              [dynamic]View_Event,
	is_consuming_view_event_queue: bool,
	collector:                     View_Model_Events_Collector,
	collector_cnt:                 int,
	outgoing_events:               [dynamic]Outgoing_View_Model_Event,
}

// Collects events between view_model_event_dispatcher_begin_emit_view_events and _end_emit_view_events.
View_Model_Events_Collector :: struct {
	view_events:     [dynamic]View_Event,
	outgoing_events: [dynamic]Outgoing_View_Model_Event,
}

Focus_Changed_Event :: struct {
	old_has_focus: bool,
	has_focus:     bool,
}

Widget_Focus_Changed_Event :: struct {
	old_has_focus: bool,
	has_focus:     bool,
}

Scroll_Changed_Event :: struct {
	old_scroll_width:  f64,
	old_scroll_left:   f64,
	old_scroll_height: f64,
	old_scroll_top:    f64,
	using event:       Scroll_Event,
}

Outgoing_View_Zones_Changed_Event :: struct {}

Hidden_Areas_Changed_Event :: struct {}

Read_Only_Edit_Attempt_Event :: struct {}

Cursor_State_Changed_Event :: struct {
	old_selections:           []Selection, // nil = none
	selections:               []Selection,
	old_model_version_id:     int,
	model_version_id:         int,
	source:                   string,
	reason:                   Cursor_Change_Reason,
	reached_max_cursor_count: bool,
}

Outgoing_View_Model_Event :: union {
	Content_Size_Changed_Event,
	Focus_Changed_Event,
	Widget_Focus_Changed_Event,
	Scroll_Changed_Event,
	Outgoing_View_Zones_Changed_Event,
	Hidden_Areas_Changed_Event,
	Read_Only_Edit_Attempt_Event,
	Cursor_State_Changed_Event,
	Model_Decorations_Changed_Event,
	Model_Language_Changed_Event,
	Model_Language_Configuration_Changed_Event,
	Model_Content_Changed_Event,
	Model_Options_Changed_Event,
	Model_Tokens_Changed_Event,
	Model_Line_Height_Changed_Event,
	Model_Font_Changed_Event,
}

content_size_changed_event_create :: proc(old_content_width, old_content_height, content_width, content_height: f64) -> Content_Size_Changed_Event {
	return {
		old_content_width = old_content_width,
		old_content_height = old_content_height,
		content_width = content_width,
		content_height = content_height,
		content_width_changed = old_content_width != content_width,
		content_height_changed = old_content_height != content_height,
	}
}

scroll_changed_event_create :: proc(
	old_scroll_width, old_scroll_left, old_scroll_height, old_scroll_top: f64,
	scroll_width, scroll_left, scroll_height, scroll_top: f64,
) -> Scroll_Changed_Event {
	return {
		old_scroll_width = old_scroll_width,
		old_scroll_left = old_scroll_left,
		old_scroll_height = old_scroll_height,
		old_scroll_top = old_scroll_top,
		event = {
			scroll_width = scroll_width,
			scroll_left = scroll_left,
			scroll_height = scroll_height,
			scroll_top = scroll_top,
			scroll_width_changed = old_scroll_width != scroll_width,
			scroll_left_changed = old_scroll_left != scroll_left,
			scroll_height_changed = old_scroll_height != scroll_height,
			scroll_top_changed = old_scroll_top != scroll_top,
		},
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Dispatcher

view_model_event_dispatcher_init :: proc(d: ^View_Model_Event_Dispatcher) {
	heap := runtime.heap_allocator()
	d^ = {}
	d.event_handlers.allocator = heap
	d.view_event_queue.allocator = heap
	d.outgoing_events.allocator = heap
	d.collector.view_events.allocator = heap
	d.collector.outgoing_events.allocator = heap
}

// Not while an event is being delivered.
view_model_event_dispatcher_destroy :: proc(d: ^View_Model_Event_Dispatcher) {
	for e in d.view_event_queue do view_event_destroy(e)
	for e in d.collector.view_events do view_event_destroy(e)
	for e in d.outgoing_events do outgoing_event_destroy(e)
	for e in d.collector.outgoing_events do outgoing_event_destroy(e)
	delete(d.view_event_queue)
	delete(d.collector.view_events)
	delete(d.outgoing_events)
	delete(d.collector.outgoing_events)
	delete(d.event_handlers)
	base.emitter_destroy(&d.on_event)
	d^ = {}
}

view_model_event_dispatcher_emit_outgoing_event :: proc(d: ^View_Model_Event_Dispatcher, e: Outgoing_View_Model_Event) {
	add_outgoing_event(d, outgoing_event_clone(e))
	emit_outgoing_events(d)
}

// Takes over the event.
@(private = "file")
add_outgoing_event :: proc(d: ^View_Model_Event_Dispatcher, e: Outgoing_View_Model_Event) {
	for &queued in d.outgoing_events {
		if merged, ok := attempt_to_merge(queued, e); ok {
			queued = merged
			return
		}
	}
	append(&d.outgoing_events, e) // not merged
}

@(private = "file")
emit_outgoing_events :: proc(d: ^View_Model_Event_Dispatcher) {
	for len(d.outgoing_events) > 0 {
		// Wait until the collector is gone and all view events are delivered.
		if d.collector_cnt > 0 || d.is_consuming_view_event_queue do return
		event := d.outgoing_events[0]
		ordered_remove(&d.outgoing_events, 0)
		if !outgoing_event_is_no_op(event) do base.fire(&d.on_event, event)
		outgoing_event_destroy(event)
	}
}

// The handler must stay in place until it is removed.
view_model_event_dispatcher_add_view_event_handler :: proc(d: ^View_Model_Event_Dispatcher, handler: ^View_Event_Handler) {
	assert(!slice.contains(d.event_handlers[:], handler), "Detected duplicate listener in ViewEventDispatcher")
	append(&d.event_handlers, handler)
}

view_model_event_dispatcher_remove_view_event_handler :: proc(d: ^View_Model_Event_Dispatcher, handler: ^View_Event_Handler) {
	if i, found := slice.linear_search(d.event_handlers[:], handler); found do ordered_remove(&d.event_handlers, i)
}

// Calls may be nested. Each needs a view_model_event_dispatcher_end_emit_view_events. The result is borrowed until the last one.
view_model_event_dispatcher_begin_emit_view_events :: proc(d: ^View_Model_Event_Dispatcher) -> ^View_Model_Events_Collector {
	d.collector_cnt += 1
	return &d.collector
}

view_model_event_dispatcher_end_emit_view_events :: proc(d: ^View_Model_Event_Dispatcher) {
	d.collector_cnt -= 1
	if d.collector_cnt == 0 {
		for e in d.collector.outgoing_events do add_outgoing_event(d, e)
		clear(&d.collector.outgoing_events)
		if len(d.collector.view_events) > 0 {
			append(&d.view_event_queue, ..d.collector.view_events[:])
			clear(&d.collector.view_events)
			if !d.is_consuming_view_event_queue do consume_view_event_queue(d)
		}
	}
	emit_outgoing_events(d)
}

view_model_event_dispatcher_emit_single_view_event :: proc(d: ^View_Model_Event_Dispatcher, event: View_Event) {
	collector := view_model_event_dispatcher_begin_emit_view_events(d)
	view_model_events_collector_emit_view_event(collector, event)
	view_model_event_dispatcher_end_emit_view_events(d)
}

@(private = "file")
consume_view_event_queue :: proc(d: ^View_Model_Event_Dispatcher) {
	d.is_consuming_view_event_queue = true
	heap := runtime.heap_allocator()
	for len(d.view_event_queue) > 0 {
		// The queue may grow meanwhile.
		events := d.view_event_queue
		d.view_event_queue = make([dynamic]View_Event, heap)

		// Handlers may be added or removed meanwhile. Unlike upstream, a handler that was removed gets nothing: it may be freed.
		handlers := slice.clone(d.event_handlers[:], heap)
		for handler in handlers {
			if slice.contains(d.event_handlers[:], handler) do view_event_handler_handle_events(handler, events[:])
		}
		delete(handlers, heap)
		for e in events do view_event_destroy(e)
		delete(events)
	}
	d.is_consuming_view_event_queue = false
}

view_model_events_collector_emit_view_event :: proc(c: ^View_Model_Events_Collector, event: View_Event) {
	append(&c.view_events, view_event_clone(event))
}

view_model_events_collector_emit_outgoing_event :: proc(c: ^View_Model_Events_Collector, e: Outgoing_View_Model_Event) {
	append(&c.outgoing_events, outgoing_event_clone(e))
}

// ---------------------------------------------------------------------------------------------------------------------
// Copies of events, on the runtime heap

@(private = "file")
view_event_clone :: proc(event: View_Event) -> View_Event {
	heap := runtime.heap_allocator()
	#partial switch e in event {
	case View_Configuration_Changed_Event:
		copied := e
		copied.source = new_clone(e.source^, heap)
		return copied
	case View_Cursor_State_Changed_Event:
		copied := e
		copied.selections = slice.clone(e.selections, heap)
		copied.model_selections = slice.clone(e.model_selections, heap)
		return copied
	case View_Reveal_Range_Request_Event:
		copied := e
		copied.source = base.text_clone(e.source, heap)
		copied.selections = slice.clone(e.selections, heap)
		return copied
	case View_Tokens_Changed_Event:
		return View_Tokens_Changed_Event{slice.clone(e.ranges, heap)}
	}
	return event
}

@(private = "file")
view_event_destroy :: proc(event: View_Event) {
	heap := runtime.heap_allocator()
	#partial switch e in event {
	case View_Configuration_Changed_Event:
		free(e.source, heap)
	case View_Cursor_State_Changed_Event:
		delete(e.selections, heap)
		delete(e.model_selections, heap)
	case View_Reveal_Range_Request_Event:
		delete(e.source, heap)
		delete(e.selections, heap)
	case View_Tokens_Changed_Event:
		delete(e.ranges, heap)
	}
}

@(private = "file")
outgoing_event_clone :: proc(event: Outgoing_View_Model_Event) -> Outgoing_View_Model_Event {
	heap := runtime.heap_allocator()
	#partial switch e in event {
	case Cursor_State_Changed_Event:
		copied := e
		copied.old_selections = slice.clone(e.old_selections, heap) if e.old_selections != nil else nil
		copied.selections = slice.clone(e.selections, heap)
		copied.source = base.text_clone(e.source, heap)
		return copied
	case Model_Language_Changed_Event:
		return Model_Language_Changed_Event{base.text_clone(e.old_language, heap), base.text_clone(e.new_language, heap), base.text_clone(e.source, heap)}
	case Model_Content_Changed_Event:
		return model_content_changed_event_clone(e, heap)
	case Model_Tokens_Changed_Event:
		return Model_Tokens_Changed_Event{e.semantic_tokens_applied, slice.clone(e.ranges, heap)}
	case Model_Line_Height_Changed_Event:
		changes := slice.clone(e.changes, heap)
		for &c in changes do c.decoration_id = base.text_clone(c.decoration_id, heap)
		return Model_Line_Height_Changed_Event{changes}
	case Model_Font_Changed_Event:
		return Model_Font_Changed_Event{slice.clone(e.changes, heap)}
	}
	return event
}

@(private = "file")
outgoing_event_destroy :: proc(event: Outgoing_View_Model_Event) {
	heap := runtime.heap_allocator()
	#partial switch e in event {
	case Cursor_State_Changed_Event:
		delete(e.old_selections, heap)
		delete(e.selections, heap)
		delete(e.source, heap)
	case Model_Language_Changed_Event:
		delete(e.old_language, heap)
		delete(e.new_language, heap)
		delete(e.source, heap)
	case Model_Content_Changed_Event:
		model_content_changed_event_destroy(e, heap)
	case Model_Tokens_Changed_Event:
		delete(e.ranges, heap)
	case Model_Line_Height_Changed_Event:
		for c in e.changes do delete(c.decoration_id, heap)
		delete(e.changes, heap)
	case Model_Font_Changed_Event:
		delete(e.changes, heap)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Merging

outgoing_event_is_no_op :: proc(event: Outgoing_View_Model_Event) -> bool {
	#partial switch e in event {
	case Content_Size_Changed_Event:
		return !e.content_width_changed && !e.content_height_changed
	case Focus_Changed_Event:
		return e.old_has_focus == e.has_focus
	case Widget_Focus_Changed_Event:
		return e.old_has_focus == e.has_focus
	case Scroll_Changed_Event:
		return !e.scroll_width_changed && !e.scroll_left_changed && !e.scroll_height_changed && !e.scroll_top_changed
	case Cursor_State_Changed_Event:
		if (e.old_selections == nil) != (e.selections == nil) do return false
		return slice.equal(e.old_selections, e.selections) && e.old_model_version_id == e.model_version_id
	}
	return false
}

// If the two can be one event, takes over both and returns it. `a` came first.
@(private = "file")
attempt_to_merge :: proc(a, b: Outgoing_View_Model_Event) -> (merged: Outgoing_View_Model_Event, ok: bool) {
	#partial switch first in a {
	case Content_Size_Changed_Event:
		second := b.(Content_Size_Changed_Event) or_return
		return content_size_changed_event_create(first.old_content_width, first.old_content_height, second.content_width, second.content_height), true
	case Focus_Changed_Event:
		second := b.(Focus_Changed_Event) or_return
		return Focus_Changed_Event{first.old_has_focus, second.has_focus}, true
	case Widget_Focus_Changed_Event:
		// As upstream, the result is a Focus_Changed_Event.
		second := b.(Widget_Focus_Changed_Event) or_return
		return Focus_Changed_Event{first.old_has_focus, second.has_focus}, true
	case Scroll_Changed_Event:
		second := b.(Scroll_Changed_Event) or_return
		return scroll_changed_event_create(
				first.old_scroll_width,
				first.old_scroll_left,
				first.old_scroll_height,
				first.old_scroll_top,
				second.scroll_width,
				second.scroll_left,
				second.scroll_height,
				second.scroll_top,
			),
			true
	case Outgoing_View_Zones_Changed_Event:
		_ = b.(Outgoing_View_Zones_Changed_Event) or_return
		return a, true
	case Hidden_Areas_Changed_Event:
		_ = b.(Hidden_Areas_Changed_Event) or_return
		return a, true
	case Read_Only_Edit_Attempt_Event:
		_ = b.(Read_Only_Edit_Attempt_Event) or_return
		return a, true
	case Cursor_State_Changed_Event:
		second := b.(Cursor_State_Changed_Event) or_return
		result := second
		result.old_selections = first.old_selections
		result.old_model_version_id = first.old_model_version_id
		result.reached_max_cursor_count = first.reached_max_cursor_count || second.reached_max_cursor_count
		heap := runtime.heap_allocator()
		delete(second.old_selections, heap)
		delete(first.selections, heap)
		delete(first.source, heap)
		return result, true
	}
	return
}
