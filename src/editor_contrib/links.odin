// Ported from vscode/src/vs/editor/contrib/links/browser/links.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
LINKS_CSS :: `
.monaco-editor .detected-link,
.monaco-editor .detected-link-active {
	text-decoration: underline;
	text-underline-position: under;
}

.monaco-editor .detected-link-active {
	cursor: pointer;
	color: var(--vscode-editorLink-activeForeground) !important;
}
`

@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("links", LINKS_CSS)}

LINK_DETECTOR_ID :: "editor.linkDetector"

// Underlines the links in the text and opens them.
Link_Detector :: struct {
	editor:          ^eb.Code_Editor,
	services:        ^platform.Services,
	refs:            int, // the editor and pending work
	is_disposed:     bool,
	providers:       ^ec.Language_Feature_Registry(ec.Link_Provider),
	debounce:        ^ec.Feature_Debounce_Information,
	compute_links:   base.Run_Once_Scheduler,
	compute_source:  ^base.Cancellation_Token_Source, // nil when no request runs
	compute_id:      int,
	shown:           ^Found_Links, // or nil
	decoration_ids:  []string, // of the shown links; owned slice
	by_decoration:   map[string]int, // index of the link
	active:          Maybe(int),
	gesture:         ^Click_Link_Gesture,
	store:           base.Disposable_Store,
}

link_detector_get :: proc(editor: ^eb.Code_Editor) -> ^Link_Detector {
	return cast(^Link_Detector)eb.code_editor_get_contribution(editor, LINK_DETECTOR_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	d := new(Link_Detector, lf_heap())
	d.editor, d.services, d.refs = editor, editor.services, 1
	d.store.items.allocator = lf_heap()
	d.by_decoration.allocator = lf_heap()
	d.providers = &lf_features(d.services).link_provider
	d.debounce = ec.language_feature_debounce_service_for(platform.services_get(d.services, ec.Language_Feature_Debounce_Service), d.providers, "Links", 1000, 4000)
	base.run_once_scheduler_init(&d.compute_links, d, proc(data: rawptr) {compute_links_now(cast(^Link_Detector)data)}, 1000)

	d.gesture = click_link_gesture_create(editor)
	base.store_add(&d.store, base.subscribe(&d.gesture.on_mouse_move_or_relevant_key_down, d, proc(data: rawptr, e: Click_Link_Move_Event) {
		d := cast(^Link_Detector)data
		clean_up_active_link(d) // always remove previous link decoration as there can only be one
		if !is_enabled(e.mouse, e.keyboard) do return
		if index, ok := find_link(d, e.mouse.target.position); ok {
			set_active(d, index, true)
			d.active = index
		}
	}))
	base.store_add(&d.store, base.subscribe(&d.gesture.on_execute, d, proc(data: rawptr, e: ^Click_Link_Mouse_Event) {
		d := cast(^Link_Detector)data
		if !is_enabled(e, nil) do return
		if link := link_detector_get_link(d, e.target.position); link != nil do link_detector_open_link(d, link, e.has_side_by_side_modifier, true)
	}))
	base.store_add(&d.store, base.subscribe(&d.gesture.on_cancel, d, proc(data: rawptr, _: struct{}) {clean_up_active_link(cast(^Link_Detector)data)}))

	base.store_add(&d.store, base.subscribe(&editor.on_did_change_configuration, d, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if !e.values[.Links] do return
		d := cast(^Link_Detector)data
		update_decorations(d, nil) // remove any links (for the getting disabled case)
		restart(d)
	}))
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_model_content, d, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		d := cast(^Link_Detector)data
		if model := eb.code_editor_get_model(d.editor); model != nil {
			base.run_once_scheduler_schedule(&d.compute_links, f64(ec.feature_debounce_information_get(d.debounce, model)))
		}
	}))
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_model, d, proc(data: rawptr, _: ec.Model_Changed_Event) {
		d := cast(^Link_Detector)data
		forget_links(d) // The decorations went with the old model.
		restart(d)
	}))
	base.store_add(&d.store, base.subscribe(&editor.on_did_change_model_language, d, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {restart(cast(^Link_Detector)data)}))
	base.store_add(&d.store, base.subscribe(&d.providers.on_did_change, d, proc(data: rawptr, _: int) {restart(cast(^Link_Detector)data)}))

	base.run_once_scheduler_schedule(&d.compute_links, 0)
	return {data = d, dispose = proc(data: rawptr) {
		d := cast(^Link_Detector)data
		d.is_disposed = true
		base.store_destroy(&d.store)
		click_link_gesture_destroy(d.gesture)
		stop(d)
		base.run_once_scheduler_destroy(&d.compute_links)
		forget_links(d)
		detector_release(d)
	}}
}

@(private = "file")
detector_release :: proc(data: rawptr) {
	d := cast(^Link_Detector)data
	d.refs -= 1
	if d.refs > 0 do return
	delete(d.by_decoration)
	free(d, lf_heap())
}

@(private = "file")
stop :: proc(d: ^Link_Detector) {
	base.run_once_scheduler_cancel(&d.compute_links)
	if d.compute_source != nil do base.cancellation_token_source_destroy(d.compute_source, true)
	d.compute_source = nil
	d.compute_id += 1
}

@(private = "file")
restart :: proc(d: ^Link_Detector) {
	stop(d)
	base.run_once_scheduler_schedule(&d.compute_links, 0)
}

@(private = "file")
compute_links_now :: proc(d: ^Link_Detector) {
	model := eb.code_editor_get_model(d.editor)
	if model == nil || !eb.code_editor_get_options(d.editor).links do return
	if ec.text_model_is_too_large_for_syncing(model) || !ec.language_feature_registry_has(d.providers, model) do return

	stop(d)
	d.compute_source = base.cancellation_token_source_create()
	Computing :: struct {
		d:       ^Link_Detector, // a reference
		id:      int,
		started: time.Tick,
	}
	c := new_clone(Computing{d, d.compute_id, time.tick_now()}, lf_heap())
	d.refs += 1
	drop :: proc(data: rawptr) {
		detector_release((cast(^Computing)data).d)
		free(data, lf_heap())
	}
	links := get_links(d.providers, model, base.cancellation_token_source_token(d.compute_source))
	base.promise_then(links, c, proc(data: rawptr, list: ^Found_Links, err: base.Error) {
		c := cast(^Computing)data
		defer drop(c)
		d := c.d
		if d.is_disposed || c.id != d.compute_id do return
		base.cancellation_token_source_destroy(d.compute_source)
		d.compute_source = nil
		if err != nil {
			base.on_unexpected_error(err)
			return
		}
		model := eb.code_editor_get_model(d.editor)
		if model == nil do return
		ec.feature_debounce_information_update(d.debounce, model, time.duration_milliseconds(time.tick_since(c.started)))
		update_decorations(d, list)
	}, drop)
	base.promise_release(links)
}

@(private = "file")
forget_links :: proc(d: ^Link_Detector) {
	clear(&d.by_decoration)
	delete(d.decoration_ids, lf_heap())
	d.decoration_ids = nil
	d.active = nil
	found_links_release(d.shown)
	d.shown = nil
}

@(private = "file")
update_decorations :: proc(d: ^Link_Detector, list: ^Found_Links) {
	if list == nil && d.shown == nil do return
	decorations: []ec.Model_Delta_Decoration
	if list != nil {
		decorations = make([]ec.Model_Delta_Decoration, len(list.links), context.temp_allocator)
		for &link, i in list.links do decorations[i] = {range = link.range, options = decoration_options(d, &link, false)}
	}
	Change :: struct {
		old:   []string,
		new_:  []ec.Model_Delta_Decoration,
		ids:   []string,
	}
	change := Change{old = d.decoration_ids, new_ = decorations}
	eb.code_editor_change_decorations(d.editor, &change, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		change := cast(^Change)data
		context.allocator = lf_heap()
		change.ids = accessor.delta_decorations(accessor.data, change.old, change.new_)
	})
	forget_links(d)
	d.decoration_ids = change.ids
	if list == nil do return
	d.shown = found_links_retain(list)
	for id, i in d.decoration_ids do d.by_decoration[id] = i
}

@(private = "file")
set_active :: proc(d: ^Link_Detector, index: int, active: bool) {
	Change :: struct {
		id:      string,
		options: ^ec.Model_Decoration_Options,
	}
	change := Change{d.decoration_ids[index], decoration_options(d, &d.shown.links[index], active)}
	eb.code_editor_change_decorations(d.editor, &change, proc(data: rawptr, accessor: ^ec.Model_Decorations_Change_Accessor) {
		change := cast(^Change)data
		accessor.change_decoration_options(accessor.data, change.id, change.options)
	})
}

@(private = "file")
clean_up_active_link :: proc(d: ^Link_Detector) {
	index, ok := d.active.?
	if !ok do return
	d.active = nil
	set_active(d, index, false)
}

@(private = "file")
is_enabled :: proc(mouse: ^Click_Link_Mouse_Event, with_key: ^Click_Link_Keyboard_Event) -> bool {
	if mouse.target.type != .Content_Text do return false
	return mouse.has_trigger_modifier || with_key != nil && with_key.key_code_is_trigger_key || mouse.is_middle_click && mouse.mouse_middle_click_action == .Open_Link
}

@(private = "file")
find_link :: proc(d: ^Link_Detector, position: Maybe(ec.Position)) -> (index: int, ok: bool) {
	model := eb.code_editor_get_model(d.editor)
	where_ := position.? or_return
	if model == nil do return
	for decoration in ec.text_model_get_decorations_in_range(model, ec.range_from_positions(where_), 0, true, allocator = context.temp_allocator) {
		if i, found := d.by_decoration[decoration.id]; found do return i, true
	}
	return
}

// nil: there is none. Borrowed until the links are computed again.
link_detector_get_link :: proc(d: ^Link_Detector, position: Maybe(ec.Position)) -> ^Found_Link {
	index, ok := find_link(d, position)
	return &d.shown.links[index] if ok else nil
}

link_detector_open_link :: proc(d: ^Link_Detector, link: ^Found_Link, open_to_side: bool, from_user_gesture := false) {
	if d.services.opener == nil do return
	Opening :: struct {
		d:                 ^Link_Detector, // a reference
		link:              ^Found_Link, // its list is retained
		open_to_side:      bool,
		from_user_gesture: bool,
	}
	o := new_clone(Opening{d, link, open_to_side, from_user_gesture}, lf_heap())
	d.refs += 1
	found_links_retain(link.list)
	drop :: proc(data: rawptr) {
		o := cast(^Opening)data
		found_links_release(o.link.list)
		detector_release(o.d)
		free(o, lf_heap())
	}
	p := found_link_resolve(link, nil)
	base.promise_then(p, o, proc(data: rawptr, _: struct{}, err: base.Error) {
		o := cast(^Opening)data
		defer drop(o)
		services := o.d.services
		if info, failed := err.?; failed {
			// different error cases
			switch info.message {
			case "invalid":
				if services.notification != nil do platform.notification_service_warn(services.notification, fmt.tprintf("Failed to open this link because it is not well-formed: %s", link_url(o.link)))
			case "missing":
				if services.notification != nil do platform.notification_service_warn(services.notification, "Failed to open this link because its target is missing.")
			case: base.on_unexpected_error(err)
			}
			return
		}
		target: platform.Open_Target
		switch url in o.link.url {
		case base.Uri: target = url
		case string:
			target = url
			if !o.d.is_disposed do if uri, ok := relative_file(eb.code_editor_get_model(o.d.editor), url); ok do target = uri
		}
		lf_ignore(platform.opener_service_open(services.opener, target, {
			open_to_side              = o.open_to_side,
			from_user_gesture         = o.from_user_gesture,
			allow_contributed_openers = true,
			allow_commands            = true,
			from_workspace            = true,
		}))
	}, drop)
	base.promise_release(p)
}

// Support for relative file URIs of the shape file://./relativeFile.txt or file:///./relativeFile.txt
@(private = "file")
relative_file :: proc(model: ^ec.Text_Model, url: string) -> (uri: base.Uri, ok: bool) {
	if model == nil || model.uri.scheme != base.SCHEMAS_FILE || !strings.has_prefix(url, base.SCHEMAS_FILE + ":") do return
	parsed := base.uri_parse(url, allocator = context.temp_allocator) or_return
	if parsed.scheme != base.SCHEMAS_FILE do return
	path := base.original_fs_path(parsed, context.temp_allocator)
	relative: string
	if strings.has_prefix(path, "/./") do relative = path[1:]
	else if strings.has_prefix(path, "//./") do relative = path[2:]
	else do return
	return base.resources_join_path(model.uri, fmt.tprintf(".%s", relative), allocator = context.temp_allocator), true
}

// "" when it is not resolved yet. Temp allocator.
@(private = "file")
link_url :: proc(link: ^Found_Link, skip_encoding := false) -> string {
	switch url in link.url {
	case string: return url
	case base.Uri: return base.uri_to_string(url, skip_encoding, context.temp_allocator)
	}
	return ""
}

// Temp allocator; the model copies it.
@(private = "file")
decoration_options :: proc(d: ^Link_Detector, link: ^Found_Link, is_active: bool) -> ^ec.Model_Decoration_Options {
	use_meta_key := eb.code_editor_get_options(d.editor).multi_cursor_modifier == .Alt_Key
	messages := make([]base.Markdown_String, 1, context.temp_allocator)
	messages[0] = hover_message(link, use_meta_key)
	return new_clone(ec.Model_Decoration_Options {
		description                = "detected-link-active" if is_active else "detected-link",
		stickiness                 = .Never_Grows_When_Typing_At_Edges,
		collapse_on_replace_edit   = true,
		inline_class_name          = "detected-link-active" if is_active else "detected-link",
		hover_message              = messages,
		hover_message_copy_content = lf_utf16(link_url(link)),
	}, context.temp_allocator)
}

@(private = "file")
hover_message :: proc(link: ^Found_Link, use_meta_key: bool) -> (message: base.Markdown_String) {
	COMMAND :: "command:"
	temp := context.temp_allocator
	url := link_url(link)
	is_command := len(url) >= len(COMMAND) && strings.equal_fold(url[:len(COMMAND)], COMMAND)
	label := link.tooltip if link.tooltip != "" else "Execute command" if is_command else "Follow link"
	kb: string
	when ODIN_OS == .Darwin do kb = "cmd + click" if use_meta_key else "option + click"
	else do kb = "ctrl + click" if use_meta_key else "alt + click"

	if link.url == nil {
		base.markdown_string_init(&message, allocator = temp)
		base.markdown_string_append_text(&message, fmt.tprintf("%s (%s)", label, kb))
		return
	}
	native_label := ""
	if is_command && strings.has_prefix(url, COMMAND) {
		// Don't show complete command arguments in the native tooltip
		id := url[len(COMMAND):]
		if end := strings.index_any(id, "?#"); end >= 0 do id = id[:end]
		if id != "" do native_label = fmt.tprintf("Execute command %s", id)
	}
	// The label, including a provider's tooltip, is plain text
	base.markdown_string_init(&message, options = {is_trusted = true}, allocator = temp)
	target, _ := strings.replace_all(link_url(link, true), " ", "%20", temp)
	base.markdown_string_append_link(&message, target, base.escape_markdown_link_text(label, temp), native_label)
	base.markdown_string_append_markdown(&message, fmt.tprintf(" (%s)", kb))
	return
}

@(private)
register_links :: proc() {
	register_get_links()
	eb.register_editor_contribution(LINK_DETECTOR_ID, create, .After_First_Render)
	eb.register_editor_action({id = "editor.action.openLink", label = "Open Link"}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		d := link_detector_get(editor)
		if d == nil || !eb.code_editor_has_model(editor) do return nil
		for selection in eb.code_editor_get_selections(editor, context.temp_allocator) {
			if link := link_detector_get_link(d, ec.range_get_end_position(selection.range)); link != nil do link_detector_open_link(d, link, false)
		}
		return nil
	})
}
