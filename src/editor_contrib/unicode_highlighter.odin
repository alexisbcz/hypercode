// Ported from vscode/src/vs/editor/contrib/unicodeHighlighter/browser/unicodeHighlighter.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

UNICODE_HIGHLIGHTER_ID :: "editor.contrib.unicodeHighlighter"

@(private = "file")
SHOW_EXCLUDE_OPTIONS_ID :: "editor.action.unicodeHighlight.showExcludeOptions"

@(private = "file")
CONFIGURE_OPTIONS :: "Configure Unicode Highlight Options"

@(private)
UNICODE_WARNING_ICON: base.Theme_Icon

// The settings that switch a kind of highlighting off. The first three have a command and are in the order of the reasons.
@(private = "file")
Disable_Action :: struct {
	id:          string, // "" without a command
	title:       string,
	short_label: string,
	setting:     string,
}

@(private = "file", rodata)
DISABLE_BY_REASON := [ec.Unicode_Highlighter_Reason_Kind]Disable_Action {
	.Ambiguous       = {
		"editor.action.unicodeHighlight.disableHighlightingOfAmbiguousCharacters", "Disable highlighting of ambiguous characters", "Disable Ambiguous Highlight",
		ec.UNICODE_HIGHLIGHT_AMBIGUOUS_CHARACTERS_KEY,
	},
	.Invisible       = {
		"editor.action.unicodeHighlight.disableHighlightingOfInvisibleCharacters", "Disable highlighting of invisible characters", "Disable Invisible Highlight",
		ec.UNICODE_HIGHLIGHT_INVISIBLE_CHARACTERS_KEY,
	},
	.Non_Basic_Ascii = {
		"editor.action.unicodeHighlight.disableHighlightingOfNonBasicAsciiCharacters", "Disable highlighting of non basic ASCII characters", "Disable Non ASCII Highlight",
		ec.UNICODE_HIGHLIGHT_NON_BASIC_ASCII_KEY,
	},
}

// ---- contribution ----

Unicode_Highlighter :: struct {
	editor:        ^eb.Code_Editor,
	banner:        ^Banner_Controller,
	banner_closed: bool, // by the user, for this document
	disposables:   base.Disposable_Store,
	// The rest is for the document and the options.
	model:         ^ec.Text_Model, // nil: nothing is highlighted
	by_viewport:   bool, // for documents that are too large for the worker
	options:       ec.Unicode_Highlighter_Options, // owned
	decorations:   eb.Editor_Decorations_Collection,
	scheduler:     base.Run_Once_Scheduler,
	session:       base.Disposable_Store,
	request:       ^Request,
}

@(private = "file")
Request :: struct {
	highlighter: ^Unicode_Highlighter, // nil: not wanted any more
	version_id:  int,
}

unicode_highlighter_get :: proc(editor: ^eb.Code_Editor) -> ^Unicode_Highlighter {
	return cast(^Unicode_Highlighter)eb.code_editor_get_contribution(editor, UNICODE_HIGHLIGHTER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	h := p2_new(Unicode_Highlighter)
	h.editor = editor
	h.banner = banner_controller_create(editor)
	h.decorations = {editor = editor}
	base.run_once_scheduler_init(&h.scheduler, h, proc(data: rawptr) {compute(cast(^Unicode_Highlighter)data)}, 250)
	p2_listen(&h.disposables, &editor.on_did_change_model, h, proc(data: rawptr, _: ec.Model_Changed_Event) {
		self := cast(^Unicode_Highlighter)data
		self.banner_closed = false
		update_highlighter(self)
	})
	if trust := editor.services.workspace_trust; trust != nil {
		p2_listen(&h.disposables, &trust.on_did_change_trust, h, proc(data: rawptr, _: bool) {update_highlighter(cast(^Unicode_Highlighter)data)})
	}
	p2_listen(&h.disposables, &editor.on_did_change_configuration, h, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Unicode_Highlighting] do update_highlighter(cast(^Unicode_Highlighter)data)
	})
	update_highlighter(h)
	return {data = h, dispose = proc(data: rawptr) {
		self := cast(^Unicode_Highlighter)data
		clear_highlighter(self)
		eb.code_editor_decorations_collection_destroy(&self.decorations)
		base.store_destroy(&self.session)
		base.store_destroy(&self.disposables)
		base.run_once_scheduler_destroy(&self.scheduler)
		banner_controller_destroy(self.banner)
		p2_free_later(self)
	}}
}

@(private = "file")
update_state :: proc(h: ^Unicode_Highlighter, state: ec.Unicode_Highlights_Result) {
	if !state.has_more {
		banner_controller_hide(h.banner)
		return
	}
	if h.banner_closed do return

	// This document contains many non-basic ASCII characters.
	most := max(state.ambiguous_character_count, state.non_basic_ascii_character_count, state.invisible_character_count)
	message: string
	reason: ec.Unicode_Highlighter_Reason_Kind
	switch {
	case state.non_basic_ascii_character_count >= most: message, reason = "This document contains many non-basic ASCII unicode characters", .Non_Basic_Ascii
	case state.ambiguous_character_count >= most: message, reason = "This document contains many ambiguous unicode characters", .Ambiguous
	case: message, reason = "This document contains many invisible unicode characters", .Invisible
	}
	action := DISABLE_BY_REASON[reason]
	banner_controller_show(h.banner, {
		id       = "unicodeHighlightBanner",
		message  = message,
		icon     = UNICODE_WARNING_ICON,
		actions  = {{label = action.short_label, href = fmt.tprintf("command:%s", action.id)}},
		data     = h,
		on_close = proc(data: rawptr) {(^Unicode_Highlighter)(data).banner_closed = true},
	})
}

@(private = "file")
cancel_request :: proc(h: ^Unicode_Highlighter) {
	if h.request != nil do h.request.highlighter = nil
	h.request = nil
}

@(private = "file")
clear_highlighter :: proc(h: ^Unicode_Highlighter) {
	cancel_request(h)
	base.store_clear(&h.session)
	base.run_once_scheduler_cancel(&h.scheduler)
	eb.editor_decorations_collection_clear(&h.decorations)
	delete(h.options.allowed_code_points, p2_heap())
	for locale in h.options.allowed_locales do p2_delete(locale)
	delete(h.options.allowed_locales, p2_heap())
	h.options = {}
	h.model = nil
}

@(private = "file")
update_highlighter :: proc(h: ^Unicode_Highlighter) {
	update_state(h, {})
	clear_highlighter(h)
	model := eb.code_editor_get_model(h.editor)
	if model == nil do return

	trust := h.editor.services.workspace_trust
	is_trusted := trust == nil || trust.is_workspace_trusted == nil || trust.is_workspace_trusted(trust.data)
	resolve :: proc(setting: ec.Unicode_Highlight_Setting, is_trusted: bool) -> bool {
		return setting == .True || setting == .In_Untrusted_Workspace && !is_trusted
	}
	internal := &eb.code_editor_get_options(h.editor).unicode_highlighting
	options := ec.Unicode_Highlighter_Options {
		non_basic_ascii      = resolve(internal.non_basic_ascii, is_trusted),
		ambiguous_characters = internal.ambiguous_characters,
		invisible_characters = internal.invisible_characters,
		include_comments     = resolve(internal.include_comments, is_trusted),
		include_strings      = resolve(internal.include_strings, is_trusted),
	}
	// Don't do anything if the feature is fully disabled
	if !options.non_basic_ascii && !options.ambiguous_characters && !options.invisible_characters do return

	code_points := make([dynamic]u32, p2_heap())
	for text in internal.allowed_characters {
		if text == "" do continue
		character, _ := utf8.decode_rune_in_string(text)
		append(&code_points, u32(character))
	}
	shrink(&code_points)
	options.allowed_code_points = code_points[:]
	options.allowed_locales = make([]string, len(internal.allowed_locales), p2_heap())
	for locale, i in internal.allowed_locales do switch locale {
	case "_os": options.allowed_locales[i] = p2_clone(base.platform_locale)
	case "_vscode": options.allowed_locales[i] = p2_clone(base.language)
	case: options.allowed_locales[i] = p2_clone(locale)
	}

	h.model, h.options = model, options
	h.by_viewport = !ec.editor_worker_can_compute(model)
	schedule :: proc(data: rawptr) {base.run_once_scheduler_schedule(&(^Unicode_Highlighter)(data).scheduler)}
	p2_listen(&h.session, &model.on_will_dispose, h, proc(data: rawptr, _: struct{}) {
		self := cast(^Unicode_Highlighter)data
		self.model = nil
		cancel_request(self)
		base.run_once_scheduler_cancel(&self.scheduler)
	})
	p2_listen(&h.session, &h.editor.on_did_change_model_content, h, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {schedule(data)})
	if h.by_viewport {
		p2_listen(&h.session, &h.editor.on_did_layout_change, h, proc(data: rawptr, _: ec.Editor_Layout_Info) {schedule(data)})
		p2_listen(&h.session, &h.editor.on_did_scroll_change, h, proc(data: rawptr, _: ec.Scroll_Event) {schedule(data)})
		p2_listen(&h.session, &h.editor.on_did_change_hidden_areas, h, proc(data: rawptr, _: struct{}) {schedule(data)})
	}
	schedule(h)
}

@(private = "file")
compute :: proc(h: ^Unicode_Highlighter) {
	cancel_request(h)
	if h.model == nil do return
	if !ec.text_model_might_contain_non_basic_ascii(h.model) {
		eb.editor_decorations_collection_clear(&h.decorations)
		return
	}
	if h.by_viewport {
		show_result(h, compute_viewport(h))
		return
	}
	r := p2_new(Request)
	r^ = {h, ec.text_model_get_version_id(h.model)}
	h.request = r
	request_destroy :: proc(data: rawptr) {
		self := cast(^Request)data
		if self.highlighter != nil do self.highlighter.request = nil
		free(self, p2_heap())
	}
	computing := ec.editor_worker_compute_unicode_highlights(h.model, h.options)
	base.promise_then(computing, r, proc(data: rawptr, result: ec.Unicode_Highlights_Result, err: base.Error) {
		self := cast(^Request)data
		defer request_destroy(self)
		if err != nil {
			if !base.is_cancellation_error(err) do base.on_unexpected_error(err)
			return
		}
		// The model may have changed in the meantime
		if h := self.highlighter; h != nil && h.model != nil && ec.text_model_get_version_id(h.model) == self.version_id do show_result(h, result)
	}, request_destroy)
	base.promise_release(computing)
}

@(private = "file")
show_result :: proc(h: ^Unicode_Highlighter, result: ec.Unicode_Highlights_Result) {
	update_state(h, result)
	// Don't show decorations if there are too many. A banner is shown instead.
	ranges := result.ranges if !result.has_more else nil
	options := get_decoration_options(!h.options.include_comments, !h.options.include_strings)
	decorations := make([]ec.Model_Delta_Decoration, len(ranges), context.temp_allocator)
	for range, i in ranges do decorations[i] = {range, options}
	eb.editor_decorations_collection_set(&h.decorations, decorations)
}

// The highlighter only knows the snapshots of the worker, so it gets one of the visible lines. Unlike in upstream the counts of the
// visible ranges are really added up, so that the banner names the right kind of characters. Temporary.
@(private = "file")
compute_viewport :: proc(h: ^Unicode_Highlighter) -> (total: ec.Unicode_Highlights_Result) {
	ranges := make([dynamic]ec.Range, context.temp_allocator)
	for range in eb.code_editor_get_visible_ranges(h.editor, context.temp_allocator) {
		text := make([dynamic]u16, context.temp_allocator)
		for line in range.start_line_number ..= range.end_line_number {
			if line > range.start_line_number do append(&text, '\n')
			append(&text, ..transmute([]u16)ec.text_model_get_line_content(h.model, line))
		}
		lines := ec.worker_text_model_create_owned(string16(text[:]), "\n", 0, context.temp_allocator)
		ambiguous := base.ambiguous_characters_get_instance(h.options.allowed_locales)
		result := ec.compute_unicode_highlights(lines, h.options, ambiguous, ec.default_word_regexp().program, allocator = context.temp_allocator)
		for r in result.ranges do append(&ranges, ec.range_delta(r, range.start_line_number - 1))
		total.ambiguous_character_count += result.ambiguous_character_count
		total.invisible_character_count += result.invisible_character_count
		total.non_basic_ascii_character_count += result.non_basic_ascii_character_count
		total.has_more ||= result.has_more
	}
	total.ranges = ranges[:]
	return
}

@(private = "file")
get_decoration_options :: proc(hide_in_comments, hide_in_strings: bool) -> ^ec.Model_Decoration_Options {
	@(static) cache: [2][2]^ec.Model_Decoration_Options
	slot := &cache[int(hide_in_comments)][int(hide_in_strings)]
	if slot^ == nil do slot^ = ec.model_decoration_options_register({
		description            = "unicode-highlight",
		stickiness             = .Never_Grows_When_Typing_At_Edges,
		class_name             = "unicode-highlight",
		show_if_collapsed      = true,
		hide_in_comment_tokens = hide_in_comments,
		hide_in_string_tokens  = hide_in_strings,
	})
	return slot^
}

Unicode_Highlighter_Decoration_Info :: struct {
	reason:     ec.Unicode_Highlighter_Reason,
	in_comment: bool,
	in_string:  bool,
}

// Why a decoration is there, if it is one of the highlighter. The list in the reason is owned by the caller.
unicode_highlighter_get_decoration_info :: proc(h: ^Unicode_Highlighter, decoration: ec.Model_Decoration, allocator := context.allocator) -> (info: Unicode_Highlighter_Decoration_Info, ok: bool) {
	if h.model == nil || !eb.editor_decorations_collection_has(&h.decorations, decoration) || !ec.is_model_decoration_visible(h.model, decoration) do return
	text := ec.text_model_get_value_in_range(h.model, decoration.range, allocator = context.temp_allocator)
	if len(text) == 0 do return
	code_point, _ := base.text_code_point_at(text, 0)
	info.reason = ec.compute_unicode_highlight_reason(rune(code_point), h.options, allocator).? or_return
	info.in_comment = ec.is_model_decoration_in_comment(h.model, decoration)
	info.in_string = ec.is_model_decoration_in_string(h.model, decoration)
	return info, true
}

// ---- hover ----

@(private = "file")
Unicode_Hover_Participant :: struct {
	using participant: Editor_Hover_Participant,
	editor:            ^eb.Code_Editor,
}

@(private = "file")
create_hover_participant :: proc(editor: ^eb.Code_Editor) -> ^Editor_Hover_Participant {
	p := p2_new(Unicode_Hover_Participant)
	p.editor = editor
	p.hover_ordinal = 5
	p.compute_sync = compute_hovers
	p.render_hover_parts = proc(participant: ^Editor_Hover_Participant, ctx: ^Editor_Hover_Render_Context, parts: []^Hover_Part) -> Rendered_Hover_Parts {
		return render_markdown_hovers(ctx, parts, (^Unicode_Hover_Participant)(participant).editor)
	}
	p.get_accessible_content = proc(_: ^Editor_Hover_Participant, part: ^Hover_Part, allocator := context.allocator) -> string {
		contents := make([]string, len((^Markdown_Hover)(part).contents), context.temp_allocator)
		for content, i in (^Markdown_Hover)(part).contents do contents[i] = content.value
		return strings.join(contents, "\n", allocator)
	}
	p.dispose = proc(participant: ^Editor_Hover_Participant) {p2_free_later(participant)}
	return p
}

@(private = "file")
code_point_to_hex :: proc(code_point: rune) -> string {return fmt.tprintf("U+%04x", int(code_point))}

@(private = "file")
format_code_point_markdown :: proc(code_point: rune) -> string {
	hex := code_point_to_hex(code_point)
	// Don't render any control characters or any invisible characters, as they cannot be seen anyways.
	if base.invisible_characters_is_invisible_character(int(code_point)) do return fmt.tprintf("`%s`", hex)
	if code_point == '`' do return fmt.tprintf("`%s` \"`` ` ``\"", hex)
	return fmt.tprintf("`%s` \"`%r`\"", hex, code_point)
}

@(private = "file")
compute_hovers :: proc(participant: ^Editor_Hover_Participant, anchor: Hover_Anchor, line_decorations: []ec.Model_Decoration, _: Hover_Start_Source, result: ^[dynamic]^Hover_Part) {
	p := cast(^Unicode_Hover_Participant)participant
	h := unicode_highlighter_get(p.editor)
	if h == nil || h.model == nil || anchor.type != .Range do return
	temp := context.temp_allocator
	existing := make([dynamic]string, temp)
	index := 300
	for decoration in line_decorations {
		info := unicode_highlighter_get_decoration_info(h, decoration, temp) or_continue
		// The text is a single character.
		text := ec.text_model_get_value_in_range(h.model, decoration.range, allocator = temp)
		character, _ := base.text_code_point_at(text, 0)
		name := format_code_point_markdown(rune(character))
		reason: string
		switch info.reason.kind {
		case .Ambiguous:
			format := "The character %s could be confused with the character %s, which is more common in source code."
			if c := info.reason.confusable_with; c == '\t' || c == '\n' || c == '\r' || c >= 0x20 && c <= 0x7E {
				format = "The character %s could be confused with the ASCII character %s, which is more common in source code."
			}
			reason = fmt.tprintf(format, name, format_code_point_markdown(info.reason.confusable_with))
		case .Invisible: reason = fmt.tprintf("The character %s is invisible.", name)
		case .Non_Basic_Ascii: reason = fmt.tprintf("The character %s is not a basic ASCII character.", name)
		}
		if slice.contains(existing[:], reason) do continue
		append(&existing, reason)

		reason_js := base.js_object_create(temp)
		base.js_object_set(reason_js, "kind", f64(int(info.reason.kind)))
		if info.reason.kind == .Ambiguous {
			base.js_object_set(reason_js, "confusableWith", fmt.tprintf("%r", info.reason.confusable_with))
			locales := base.js_array_create(temp)
			for locale in info.reason.not_ambiguous_in_locales do append(&locales.items, base.js_string(locale, temp))
			base.js_object_set(reason_js, "notAmbiguousInLocales", locales)
		}
		arguments := base.js_object_create(temp)
		base.js_object_set(arguments, "codePoint", f64(character))
		base.js_object_set(arguments, "reason", reason_js)
		base.js_object_set(arguments, "inComment", info.in_comment)
		base.js_object_set(arguments, "inString", info.in_string)

		// Our own text, trusted for the one command.
		commands := [1]string{SHOW_EXCLUDE_OPTIONS_ID}
		markdown: base.Markdown_String
		base.markdown_string_init(&markdown, options = {is_trusted = base.Markdown_String_Trusted_Options{commands[:]}}, allocator = temp)
		base.markdown_string_append_markdown(&markdown, reason)
		base.markdown_string_append_text(&markdown, " ")
		base.markdown_string_append_link(&markdown, base.create_command_uri(SHOW_EXCLUDE_OPTIONS_ID, arguments, allocator = temp), "Adjust settings", CONFIGURE_OPTIONS)
		append(result, markdown_hover_create(p, decoration.range, {markdown}, false, index))
		index += 1
	}
}

// ---- commands ----

@(private = "file")
disable_setting :: proc(services: ^platform.Services, setting: string) -> ^base.Promise(struct{}) {
	if services.configuration == nil do return p2_done()
	return platform.configuration_service_update_value(services.configuration, setting, false)
}

// Adds `name` to a setting with a map from names to booleans.
@(private = "file")
allow_in_setting :: proc(services: ^platform.Services, setting: string, existing: base.Js_Value, name: string) -> ^base.Promise(struct{}) {
	value, ok := base.js_value_clone(existing, context.temp_allocator).(^base.Js_Object)
	if !ok || value == nil do value = base.js_object_create(context.temp_allocator)
	base.js_object_set(value, name, true)
	return platform.configuration_service_update_value(services.configuration, setting, value)
}

@(private = "file")
Exclude_Option :: struct {
	using item:       pui.Quick_Pick_Item, // owns the label
	setting:          string, // to switch off
	locale:           string, // or the locale to allow, owned
	character:        rune, // or the character to allow
}

@(private = "file")
Options_Picker :: struct {
	services: ^platform.Services,
	options:  [dynamic]^Exclude_Option,
}

@(private = "file")
picker_destroy :: proc(data: rawptr) {
	p := cast(^Options_Picker)data
	for option in p.options {
		base.text_delete_utf16(option.label, p2_heap())
		p2_delete(option.locale)
		free(option, p2_heap())
	}
	delete(p.options)
	free(p, p2_heap())
}

@(private = "file")
show_exclude_options :: proc(_: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
	nothing :: proc() -> ^base.Promise(base.Js_Value) {return base.promise_resolved(base.Js_Value(nil))}
	quick_input := platform.services_get(services, pui.Quick_Input_Service)
	given, is_object := platform.command_arg_js(args, 0).(^base.Js_Object)
	if !is_object || quick_input == nil || services.configuration == nil do return nothing()
	number, has_code_point := base.js_object_get(given, "codePoint").(f64)
	reason, has_reason := base.js_object_get(given, "reason").(^base.Js_Object)
	if !has_code_point || !has_reason || number < 0 || number > utf8.MAX_RUNE do return nothing()
	kind_number, has_kind := base.js_object_get(reason, "kind").(f64)
	if !has_kind || kind_number < 0 || kind_number > f64(int(max(ec.Unicode_Highlighter_Reason_Kind))) do return nothing()
	kind := ec.Unicode_Highlighter_Reason_Kind(int(kind_number))
	character := rune(number)

	p := p2_new(Options_Picker)
	p.services = services
	p.options.allocator = p2_heap()
	add :: proc(p: ^Options_Picker, label: string) -> ^Exclude_Option {
		option := p2_new(Exclude_Option)
		option.label = p2_utf16(label, p2_heap())
		option.data = option
		append(&p.options, option)
		return option
	}
	if locales, ok := base.js_object_get(reason, "notAmbiguousInLocales").(^base.Js_Array); ok && kind == .Ambiguous do for value in locales.items {
		locale := value.(string) or_continue
		add(p, fmt.tprintf("Allow unicode characters that are more common in the language \"%s\".", locale)).locale = p2_clone(locale)
	}
	hex := code_point_to_hex(character)
	is_invisible := base.invisible_characters_is_invisible_character(int(character))
	add(p, fmt.tprintf("Exclude %s (invisible character) from being highlighted", hex) if is_invisible else fmt.tprintf("Exclude %s \"%r\" from being highlighted", hex, character)).character = character
	if in_comment, _ := base.js_object_get(given, "inComment").(bool); in_comment {
		add(p, "Disable highlighting of characters in comments").setting = ec.UNICODE_HIGHLIGHT_INCLUDE_COMMENTS_KEY
	} else if in_string, _ := base.js_object_get(given, "inString").(bool); in_string {
		add(p, "Disable highlighting of characters in strings").setting = ec.UNICODE_HIGHLIGHT_INCLUDE_STRINGS_KEY
	}
	add(p, DISABLE_BY_REASON[kind].title).setting = DISABLE_BY_REASON[kind].setting

	items := make([]^pui.Quick_Pick_Item, len(p.options), p2_heap())
	for option, i in p.options do items[i] = option
	picks := base.promise_resolved(items, proc(value: []^pui.Quick_Pick_Item) {delete(value, p2_heap())})
	picking := pui.quick_input_service_pick(quick_input, picks, {title = CONFIGURE_OPTIONS})
	base.promise_release(picks)
	base.promise_then(picking, p, proc(data: rawptr, result: pui.Quick_Pick_Result, err: base.Error) {
		self := cast(^Options_Picker)data
		defer picker_destroy(self)
		if err != nil {
			base.on_unexpected_error(err)
			return
		}
		if len(result.items) == 0 do return
		option := cast(^Exclude_Option)result.items[0].data
		configuration := self.services.configuration
		updating: ^base.Promise(struct{})
		switch {
		case option.setting != "": updating = disable_setting(self.services, option.setting)
		case option.locale != "":
			existing := platform.configuration_service_inspect(configuration, ec.UNICODE_HIGHLIGHT_ALLOWED_LOCALES_KEY).targets[.User].merged
			updating = allow_in_setting(self.services, ec.UNICODE_HIGHLIGHT_ALLOWED_LOCALES_KEY, existing, option.locale)
		case:
			existing := platform.configuration_service_get_value(configuration, ec.UNICODE_HIGHLIGHT_ALLOWED_CHARACTERS_KEY)
			updating = allow_in_setting(self.services, ec.UNICODE_HIGHLIGHT_ALLOWED_CHARACTERS_KEY, existing, fmt.tprintf("%r", option.character))
		}
		base.promise_then(updating, nil, proc(_: rawptr, _: struct{}, update_err: base.Error) {
			if update_err != nil do base.on_unexpected_error(update_err)
		})
		base.promise_release(updating)
	}, picker_destroy)
	base.promise_release(picking)
	return nothing()
}

register_unicode_highlighter :: proc() {
	UNICODE_WARNING_ICON = platform.register_icon("extensions-warning-message", base.CODICON_WARNING, "Icon shown with a warning message in the extensions editor.")
	for &action in DISABLE_BY_REASON {
		_ = platform.register_action2({
			command = {id = action.id, title = platform.command_title(action.title)},
			data    = &action,
			run     = proc(data: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
				return lf_command_map(disable_setting(services, (^Disable_Action)(data).setting), proc(_: struct{}) -> base.Js_Value {return nil})
			},
		})
	}
	_ = platform.register_action2({command = {id = SHOW_EXCLUDE_OPTIONS_ID, title = platform.command_title("Show Exclude Options")}, run = show_exclude_options})
	eb.register_editor_contribution(UNICODE_HIGHLIGHTER_ID, create, .After_First_Render)
	register_hover_participant(create_hover_participant)
}
