// The Markdown preview: an editor that shows a Markdown document, follows its changes while it is edited, and scrolls together with it.
// Nothing in a document can act by itself: pictures come from the folders of the workspace only (from the network after the user has
// switched that on), commands never run, and a link that leaves the editor is confirmed first.
// Behaviour follows vscode/extensions/markdown-language-features (MIT).
package wb_language

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "core:unicode"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:theming"
import wb "hc:workbench"
import "hc:words"

@(private = "file")
PREVIEW_INPUT :: "hypercode.input.markdownPreview"
@(private = "file")
PREVIEW_PANE :: "hypercode.markdownPreview"
@(private = "file")
PREVIEW_EDITOR :: "vscode.markdown.preview.editor"
@(private = "file")
REMOTE_IMAGES :: "markdown.preview.remoteImages"
@(private = "file")
MAX_REMOTE_IMAGE :: 20 * 1024 * 1024
@(private = "file")
SYNC_PAUSE :: 120 * time.Millisecond // after one side has scrolled the other, its answer is not sent back

@(private = "file")
Preview_Input :: struct {
	using input: wb.Editor_Input, // first field
	w:           ^wb.Workbench,
	uri:         base.Uri, // owned
	locked:      bool, // stays with its document when another one becomes active
}

// The line of the source where a block starts, from 0.
@(private = "file")
Place :: struct {
	line:    f64,
	element: ^dom.Element,
}

// A picture from the network. It outlives the pane until its download has ended.
@(private = "file")
Remote_Image :: struct {
	pane:  ^Preview_Pane, // nil when nobody waits
	url:   string, // owned
	path:  string, // owned; of the temporary file, "" while loading and after a failure
	done:  bool,
	bytes: []u8, // owned, between the threads
}

@(private = "file")
Opening :: struct {
	pane: ^Preview_Pane, // nil when it shows something else now
	out:  ^base.Promise(struct{}),
}

@(private = "file")
Preview_Pane :: struct {
	using pane:   wb.Editor_Pane, // first field
	w:            ^wb.Workbench,
	content:      ^dom.Element,
	message:      ^dom.Element,
	view:         ^base_ui.Markdown_View,
	input:        ^Preview_Input, // a reference
	file:         ^wb.Text_File, // a reference
	opening:      ^Opening,
	places:       [dynamic]Place,
	line_count:   int,
	remote:       [dynamic]^Remote_Image,
	timer:        base.Timer,
	wanted_line:  Maybe(f64), // to show after the text has been drawn
	fragment:     string, // owned; the heading to show then
	marked:       ^dom.Element, // the block with the cursor
	quiet_until:  time.Tick, // the scroll events of the preview until then come from the editor
	editor_quiet: time.Tick, // and the other way round
	store:        base.Disposable_Store,
	watch:        base.Disposable_Store, // of the document
	editors:      base.Disposable_Store, // of the code editors that show it
}

@(init, private = "file")
register_css :: proc "contextless" () {base_ui.register_widget_css("~markdown-preview", CSS)}

@(private = "file")
CSS :: `
.markdown-preview { position: relative; overflow: auto; box-sizing: border-box; outline: none; color: var(--vscode-editor-foreground); background-color: var(--vscode-editor-background); user-select: text; -webkit-user-select: text; cursor: auto; }
.markdown-preview-content { position: relative; padding: 14px 26px 60px 26px; }
.markdown-preview-message { padding: 14px 26px; color: var(--vscode-descriptionForeground); }
.markdown-preview .rendered-markdown { line-height: inherit; }
.markdown-preview h1, .markdown-preview h2, .markdown-preview h3, .markdown-preview h4, .markdown-preview h5, .markdown-preview h6 { font-weight: 600; margin: 24px 0 16px 0; line-height: 1.25; }
.markdown-preview .rendered-markdown > :first-child { margin-top: 0; }
.markdown-preview h1 { font-size: 2em; padding-bottom: 0.3em; border-bottom: 1px solid var(--vscode-panel-border, rgba(128,128,128,0.35)); }
.markdown-preview h2 { font-size: 1.5em; padding-bottom: 0.3em; border-bottom: 1px solid var(--vscode-panel-border, rgba(128,128,128,0.35)); }
.markdown-preview h3 { font-size: 1.25em; }
.markdown-preview h4 { font-size: 1em; }
.markdown-preview h5 { font-size: 0.875em; }
.markdown-preview h6 { font-size: 0.85em; }
.markdown-preview p, .markdown-preview ul, .markdown-preview ol, .markdown-preview pre, .markdown-preview blockquote { margin-bottom: 16px; }
.markdown-preview pre { padding: 16px; border: 1px solid var(--vscode-widget-border, transparent); }
.markdown-preview hr { border: 0; height: 1px; border-bottom: 1px solid var(--vscode-panel-border, rgba(128,128,128,0.35)); margin: 16px 0; }
.markdown-preview table { border-collapse: collapse; margin-bottom: 16px; }
.markdown-preview th { text-align: left; border-bottom: 1px solid var(--vscode-panel-border, rgba(128,128,128,0.69)); }
.markdown-preview th, .markdown-preview td { padding: 5px 10px; }
.markdown-preview tbody > tr + tr > td { border-top: 1px solid var(--vscode-panel-border, rgba(128,128,128,0.35)); }
.markdown-preview img { max-width: 100%; }
.markdown-preview .code-active-line { box-shadow: -7px 0 0 var(--vscode-editor-background), -10px 0 0 var(--vscode-editorLineNumber-activeForeground, rgba(128,128,128,0.6)); }
.markdown-preview:focus { outline: none; }
`

@(private = "file")
LINK_VALUES := [?]base.Js_Value{"inPreview", "inEditor"}
@(private = "file")
LINK_TEXTS := [?]string{"Try to open links in the Markdown preview.", "Try to open links in the editor."}

@(private)
register_markdown_preview :: proc() {
	wb.register_disposable({dispose = proc(_: rawptr, _: u64) {
		if allowed_html.markup.elements != nil do words.editor_html_destroy(&allowed_html, heap())
		allowed_html = {}
	}})
	wb.register_editor_pane({id = PREVIEW_PANE, name = "Markdown Preview", input_types = {PREVIEW_INPUT}, create = pane_create})
	for pattern in ([?]string{"*.md", "*.markdown", "*.mdown", "*.mkd", "*.mkdn", "*.mdwn"}) {
		wb.register_editor_opener({
			id = PREVIEW_EDITOR, label = "Markdown Preview", pattern = pattern, priority = .Option,
			create_input = proc(_: rawptr, w: ^wb.Workbench, untyped: platform.Untyped_Editor_Input) -> ^wb.Editor_Input {
				uri, ok := untyped.resource.?
				return preview_input_create(w, uri, true) if ok else nil
			},
		})
	}
	wb.register_editor_serializer({
		type_id = PREVIEW_INPUT,
		serialize = proc(_: rawptr, _: ^wb.Workbench, input: ^wb.Editor_Input, allocator := context.allocator) -> (text: string, ok: bool) {
			i := cast(^Preview_Input)input
			if i.uri.scheme == base.SCHEMAS_UNTITLED do return
			o := base.js_object_create(context.temp_allocator)
			base.js_object_set(o, "resource", base.js_string(uri_key(i.uri), context.temp_allocator))
			base.js_object_set(o, "locked", i.locked)
			return base.js_value_stringify(o, false, allocator), true
		},
		deserialize = proc(_: rawptr, w: ^wb.Workbench, text: string) -> ^wb.Editor_Input {
			o, is_object := base.json_parse(text, allocator = context.temp_allocator).(^base.Js_Object)
			if !is_object do return nil
			uri, ok := base.uri_parse(wb.sh_text(base.js_object_get(o, "resource")), allocator = context.temp_allocator)
			if !ok || uri.scheme == "" do return nil
			return preview_input_create(w, uri, wb.sh_json_bool(o, "locked"))
		},
	})

	in_preview := platform.context_key_expr_equals("activeEditor", PREVIEW_PANE)
	is_markdown := platform.context_key_expr_and(platform.context_key_expr_equals("resourceLangId", "markdown"), platform.context_key_expr_not_equals("activeEditor", PREVIEW_PANE))
	in_editor := platform.context_key_expr_and(platform.context_key_expr_equals("editorLangId", "markdown"), platform.context_key_expr_not_equals("activeEditor", PREVIEW_PANE))
	on_file := platform.context_key_expr_equals("resourceLangId", "markdown")
	command("markdown.showPreview", "Open Preview", "Markdown", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> Value_Promise {
		if uri, ok := document_of(w, args); ok do show_preview(w, uri, {}, false)
		return nil
	}, {keys = {primary = CMD | SHIFT | code(.Key_V)}, key_when = in_editor, menus = {
		{id = platform.MENU_EXPLORER_CONTEXT, when_ = on_file, group = "navigation", order = 30},
		{id = platform.MENU_EDITOR_TITLE_CONTEXT, when_ = is_markdown, group = "1_open", order = 30},
	}})
	command("markdown.showPreviewToSide", "Open Preview to the Side", "Markdown", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> Value_Promise {
		if uri, ok := document_of(w, args); ok do show_preview(w, uri, {to_side = true, preserve_focus = true}, false)
		return nil
	}, {keys = {primary = base.key_chord(CMD | code(.Key_K), code(.Key_V))}, key_when = in_editor, icon = base.CODICON_OPEN_PREVIEW.id, menus = {
		{id = platform.MENU_EDITOR_TITLE, when_ = is_markdown, group = "navigation", order = 1},
	}})
	command("markdown.showLockedPreviewToSide", "Open Locked Preview to the Side", "Markdown", proc(_: rawptr, w: ^wb.Workbench, args: []any) -> Value_Promise {
		if uri, ok := document_of(w, args); ok do show_preview(w, uri, {to_side = true, preserve_focus = true}, true)
		return nil
	}, {})
	command("markdown.showSource", "Show Source", "Markdown", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if p := active_preview(w); p != nil do show_source(p, line_at_top(p))
		return nil
	}, {when_ = in_preview, icon = base.CODICON_GO_TO_FILE.id, menus = {{id = platform.MENU_EDITOR_TITLE, when_ = in_preview, group = "navigation", order = 1}}})
	command("markdown.preview.toggleLock", "Toggle Preview Locking", "Markdown", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if p := active_preview(w); p != nil && p.input != nil {
			p.input.locked = !p.input.locked
			base.fire(&p.input.on_did_change_label, struct{}{})
		}
		return nil
	}, {when_ = in_preview, menus = {{id = platform.MENU_EDITOR_TITLE, when_ = in_preview, group = "1_markdown"}}})
	command("markdown.preview.refresh", "Refresh Preview", "Markdown", proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if p := active_preview(w); p != nil {
			remote_clear(p)
			base_ui.markdown_view_invalidate(p.view)
			render(p)
		}
		return nil
	}, {when_ = in_preview, menus = {{id = platform.MENU_EDITOR_TITLE, when_ = in_preview, group = "1_markdown"}}})

	remote := wb.setting_bool(REMOTE_IMAGES, "Load pictures from the internet (HTTPS only) in the Markdown preview. The server of a picture learns your address and that you opened the document. Never happens in a folder that is not trusted.", false)
	remote.schema.scope = .Application
	remote.schema.restricted = true
	settings := [?]wb.Setting {
		wb.setting_bool("markdown.preview.breaks", "Show the line breaks of a paragraph as line breaks.", false),
		wb.setting_string("markdown.preview.fontFamily", "The font family of the Markdown preview. Empty: the font of the user interface.", ""),
		wb.setting_number("markdown.preview.fontSize", "The font size in pixels of the Markdown preview.", 14),
		wb.setting_number("markdown.preview.lineHeight", "The line height of the Markdown preview, relative to the font size.", 1.6),
		wb.setting_bool("markdown.preview.scrollPreviewWithEditor", "When a Markdown editor is scrolled, scroll the preview with it.", true),
		wb.setting_bool("markdown.preview.scrollEditorWithPreview", "When a Markdown preview is scrolled, scroll the editor with it.", true),
		wb.setting_bool("markdown.preview.markEditorSelection", "Mark the block with the cursor of the editor in the preview.", true),
		wb.setting_bool("markdown.preview.doubleClickToSwitchToEditor", "Double-click in the preview to go to that place in the editor.", true),
		wb.setting_enum("markdown.preview.openMarkdownLinks", "How links to other Markdown files open from the preview.", "inPreview", LINK_VALUES[:], LINK_TEXTS[:]),
		remote,
	}
	wb.register_settings("markdown", "Markdown", 20, settings[:])

	wb.register_feature({id = "language.markdownPreview", phase = .Ready, create = proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
		return sh_box(base.subscribe(&w.editors.on_did_active_editor_change, w, proc(data: rawptr, _: struct{}) {follow_active(cast(^wb.Workbench)data)}))
	}, destroy = proc(instance: rawptr) {
		d := cast(^base.Disposable)instance
		base.dispose(d)
		free(d, heap())
	}})
}

@(private = "file")
sh_box :: proc(d: base.Disposable) -> rawptr {
	out := wb.sh_new(base.Disposable)
	out^ = d
	return out
}

// The raw HTML that a document may use; made by the first preview, freed with the application.
@(private = "file")
allowed_html: words.Editor_Html

// ---- Commands

@(private = "file")
document_of :: proc(w: ^wb.Workbench, args: []any) -> (uri: base.Uri, ok: bool) {
	for arg in args do if u, is_uri := arg.(base.Uri); is_uri do return u, true
	if model := active_model(w); model != nil do return model.uri, true
	if w.editors.active_input == nil do return
	input := w.editors.active_input(w.editors.data)
	if input == nil do return
	return input.resource.?
}

@(private = "file")
active_preview :: proc(w: ^wb.Workbench) -> ^Preview_Pane {
	if w.editors.active_pane == nil do return nil
	pane := w.editors.active_pane(w.editors.data)
	if pane == nil || pane.descriptor == nil || pane.descriptor.id != PREVIEW_PANE do return nil
	return cast(^Preview_Pane)pane
}

@(private = "file")
show_preview :: proc(w: ^wb.Workbench, uri: base.Uri, how: Reveal, locked: bool, fragment := "") {
	if w.editors.open_input == nil do return
	input := preview_input_create(w, uri, locked)
	defer wb.editor_input_release(input)
	options: platform.Text_Editor_Options
	options.preserve_focus = how.preserve_focus
	options.pinned = true
	p := w.editors.open_input(w.editors.data, input, options, .Side_Group if how.to_side else .Active_Group)
	defer base.promise_release(p)
	Shown :: struct {
		window:   int,
		fragment: string, // owned
	}
	shown := wb.sh_new(Shown)
	shown^ = {w.id, wb.sh_clone(fragment)}
	_ = wb.sh_then(p, shown, proc(data: rawptr, pane: ^wb.Editor_Pane, err: base.Error) {
		shown := cast(^Shown)data
		w := wb.application_get_window(shown.window)
		if w == nil do return
		if err != nil do wb.sh_report(w, err)
		if err != nil || pane == nil || shown.fragment == "" || pane.descriptor.id != PREVIEW_PANE do return
		go_to_heading(cast(^Preview_Pane)pane, shown.fragment)
	}, proc(data: rawptr) {
		shown := cast(^Shown)data
		wb.sh_drop(shown.fragment)
		free(shown, heap())
	})
}

@(private = "file")
show_source :: proc(p: ^Preview_Pane, line: f64) {
	if p.input == nil do return
	n := int(line) + 1
	open_at(p.w, p.input.uri, ec.Range{n, 1, n, 1})
}

// A preview that is not locked goes on with the Markdown document that becomes active.
@(private = "file")
follow_active :: proc(w: ^wb.Workbench) {
	model := active_model(w)
	if model == nil || w.closing || ec.text_model_get_language_id(model) != "markdown" do return
	inputs := w.editors.visible_inputs(w.editors.data, context.temp_allocator)
	for input in inputs do if input.type_id == PREVIEW_INPUT && base.resources_is_equal((cast(^Preview_Input)input).uri, model.uri) do return
	for input in inputs {
		if input.type_id != PREVIEW_INPUT do continue
		i := cast(^Preview_Input)input
		if i.locked do continue
		old := i.uri
		i.uri = base.uri_clone(model.uri, heap())
		i.resource = i.uri
		base.fire(&i.on_did_change_label, struct{}{})
		base.uri_destroy(old, heap())
		return
	}
}

// ---- Input

@(private = "file")
input_procs := wb.Editor_Input_Procs {
	get_name = proc(input: ^wb.Editor_Input, allocator := context.allocator) -> string {
		i := cast(^Preview_Input)input
		return fmt.aprintf("[Preview] %s" if i.locked else "Preview %s", base_name(i.uri), allocator = allocator)
	},
	get_description = proc(input: ^wb.Editor_Input, verbosity: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Preview_Input)input
		folder := base.resources_dirname(i.uri, context.temp_allocator)
		if verbosity == .Short do return strings.clone(base.resources_basename(folder), allocator)
		return platform.label_service_get_uri_label(i.w.services.labels, folder, {relative = verbosity == .Medium}, allocator)
	},
	get_icon = proc(_: ^wb.Editor_Input) -> base.Theme_Icon {return base.CODICON_OPEN_PREVIEW},
	matches = proc(input, other: ^wb.Editor_Input) -> bool {
		if input == other do return true
		if other.type_id != PREVIEW_INPUT do return false
		return base.resources_is_equal((cast(^Preview_Input)input).uri, (cast(^Preview_Input)other).uri)
	},
	copy = proc(input: ^wb.Editor_Input) -> ^wb.Editor_Input {
		i := cast(^Preview_Input)input
		return preview_input_create(i.w, i.uri, i.locked)
	},
	destroy = proc(input: ^wb.Editor_Input) {
		i := cast(^Preview_Input)input
		base.uri_destroy(i.uri, heap())
		free(i, heap())
	},
}

@(private = "file")
preview_input_create :: proc(w: ^wb.Workbench, uri: base.Uri, locked: bool) -> ^wb.Editor_Input {
	i := wb.sh_new(Preview_Input)
	wb.editor_input_init(i, PREVIEW_INPUT, &input_procs, {.Readonly})
	i.editor_id = PREVIEW_EDITOR
	i.w, i.uri, i.locked = w, base.uri_clone(uri, heap()), locked
	i.resource = i.uri
	return i
}

// ---- Pane

@(private = "file")
pane_procs := wb.Editor_Pane_Procs {
	set_input = proc(pane: ^wb.Editor_Pane, input: ^wb.Editor_Input, _: ^platform.Text_Editor_Options, _: base.Cancellation_Token) -> ^base.Promise(struct{}) {
		p := cast(^Preview_Pane)pane
		clear_input(p)
		p.input = cast(^Preview_Input)wb.editor_input_retain(input)
		return show_document(p)
	},
	clear_input = proc(pane: ^wb.Editor_Pane) {clear_input(cast(^Preview_Pane)pane)},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		dom.style_set_px(pane.element, .Width, width)
		dom.style_set_px(pane.element, .Height, height)
	},
	focus = proc(pane: ^wb.Editor_Pane) {dom.focus(pane.element, true)},
	get_view_state = proc(pane: ^wb.Editor_Pane) -> base.Js_Value {
		o := base.js_object_create(heap())
		base.js_object_set(o, "line", line_at_top(cast(^Preview_Pane)pane))
		return o
	},
	restore_view_state = proc(pane: ^wb.Editor_Pane, state: base.Js_Value) {
		p := cast(^Preview_Pane)pane
		o, ok := state.(^base.Js_Object)
		if !ok do return
		line := max(wb.sh_json_number(o, "line"), 0)
		if len(p.places) > 0 do scroll_to_line(p, line)
		else do p.wanted_line = line
	},
	destroy = proc(pane: ^wb.Editor_Pane) {
		p := cast(^Preview_Pane)pane
		clear_input(p)
		base.store_destroy(&p.store)
		base.store_destroy(&p.watch)
		base.store_destroy(&p.editors)
		base_ui.markdown_view_destroy(p.view)
		delete(p.places)
		delete(p.remote)
		base.emitter_destroy(&p.on_did_change_selection)
		base.emitter_destroy(&p.on_did_change_control)
		base.emitter_destroy(&p.on_did_focus)
		wb.sh_release(&p.element)
		free(p, heap())
	},
}

@(private = "file")
pane_create :: proc(_: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
	p := wb.sh_new(Preview_Pane)
	p.w, p.procs = w, &pane_procs
	p.minimum_width, p.minimum_height = 220, 70
	p.places.allocator, p.remote.allocator = heap(), heap()
	p.store.items.allocator, p.watch.items.allocator, p.editors.items.allocator = heap(), heap(), heap()
	p.element = wb.sh_element(w.doc, "markdown-preview")
	dom.set_attribute(p.element, "tabindex", "0")
	dom.set_attribute(p.element, "role", "document")
	p.message = wb.sh_append(p.element, "markdown-preview-message")
	wb.sh_show(p.message, false)
	p.content = wb.sh_append(p.element, "markdown-preview-content")
	p.view = base_ui.markdown_view_create(w.doc, {link_handler = {p, on_link}, highlight_data = w, highlight = markdown_highlight})
	dom.append_child(p.content, p.view.element)
	apply_settings(p)

	wb.sh_listen(&p.store, p.element, .Focusin, p, proc(data: rawptr, _: ^dom.Event) {base.fire(&(cast(^Preview_Pane)data).on_did_focus, struct{}{})})
	wb.sh_listen(&p.store, p.element, .Scroll, p, proc(data: rawptr, _: ^dom.Event) {scroll_editors(cast(^Preview_Pane)data)})
	wb.sh_listen(&p.store, p.element, .Dblclick, p, proc(data: rawptr, e: ^dom.Event) {
		p := cast(^Preview_Pane)data
		if !wb.sh_bool(p.w, "markdown.preview.doubleClickToSwitchToEditor", true) do return
		if e.target != nil {
			from := e.target if e.target.kind == .Element else e.target.parent
			if from != nil && dom.closest(from, "a[data-node]") != nil do return
		}
		show_source(p, y_to_line(p, e.client_y - dom.get_bounding_client_rect(p.content).y))
	})
	base.store_add(&p.store, base.subscribe(&w.services.configuration.on_did_change_configuration, p, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		p := cast(^Preview_Pane)data
		if !wb.sh_affects(e, "markdown.preview") do return
		apply_settings(p)
		base_ui.markdown_view_invalidate(p.view)
		schedule(p)
	}))
	base.store_add(&p.store, base.subscribe(&w.services.workspace.on_did_change_workspace_folders, p, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
		// Other pictures may be shown now
		p := cast(^Preview_Pane)data
		base_ui.markdown_view_invalidate(p.view)
		schedule(p)
	}))
	base.store_add(&p.store, base.subscribe(&wb.application().themes.on_did_change, p, proc(data: rawptr, _: ^theming.Theme) {
		p := cast(^Preview_Pane)data
		if p.view.tree != nil do base_ui.markdown_view_refresh_code(p.view)
	}))
	base.store_add(&p.store, base.subscribe(&w.editors.on_did_visible_editors_change, p, proc(data: rawptr, _: struct{}) {watch_editors(cast(^Preview_Pane)data)}))
	editors := w.editor_services.code_editors
	base.store_add(&p.store, base.subscribe(&editors.on_code_editor_remove, p, proc(data: rawptr, _: ^eb.Code_Editor) {watch_editors(cast(^Preview_Pane)data)}))
	return p
}

@(private = "file")
apply_settings :: proc(p: ^Preview_Pane) {
	size := clamp(wb.sh_number(p.w, "markdown.preview.fontSize", 14), 6, 100)
	height := clamp(wb.sh_number(p.w, "markdown.preview.lineHeight", 1.6), 0.8, 5)
	dom.style_set_px(p.content, .Font_Size, size)
	dom.style_set(p.content, .Line_Height, fmt.tprint(height))
	dom.style_set(p.content, .Font_Family, wb.sh_string(p.w, "markdown.preview.fontFamily"))
}

// Everything that belongs to the document; the input stays.
@(private = "file")
clear_document :: proc(p: ^Preview_Pane) {
	wb.sh_clear_timer(&p.timer)
	if p.opening != nil do p.opening.pane = nil
	p.opening = nil
	base.store_clear(&p.watch)
	base.store_clear(&p.editors)
	clear(&p.places)
	p.marked, p.wanted_line = nil, nil
	wb.sh_assign(&p.fragment, "")
	base_ui.markdown_view_clear(p.view)
	base_ui.markdown_view_invalidate(p.view)
	remote_clear(p)
	if p.file != nil do wb.text_file_release(p.file)
	p.file = nil
}

@(private = "file")
clear_input :: proc(p: ^Preview_Pane) {
	clear_document(p)
	if p.input != nil do wb.editor_input_release(p.input)
	p.input = nil
}

@(private = "file")
show_message :: proc(p: ^Preview_Pane, text: string) {
	dom.set_text_utf8(p.message, text)
	wb.sh_show(p.message, text != "")
	wb.sh_show(p.content, text == "")
}

// Loads the document of the input. The reference goes to the caller.
@(private = "file")
show_document :: proc(p: ^Preview_Pane) -> ^base.Promise(struct{}) {
	base.store_add(&p.watch, base.subscribe(&p.input.on_did_change_label, p, proc(data: rawptr, _: struct{}) {
		// The input has another document. Not in the middle of its own event
		base.set_timeout(0, wb.editor_input_retain((cast(^Preview_Pane)data).input), proc(data: rawptr) {
			input := cast(^Preview_Input)data
			defer wb.editor_input_release(input)
			for pane in panes do if pane.input == input && (pane.file == nil || !base.resources_is_equal(pane.file.resource, input.uri)) {
				clear_document(pane)
				base.promise_release(show_document(pane))
			}
		})
	}))
	panes_add(p)
	p.file = wb.text_file_acquire(wb.editors_of(p.w).files, p.input.uri)
	if p.file == nil {
		show_message(p, "This document cannot be shown.")
		return base.promise_resolved(struct{}{})
	}
	o := wb.sh_new(Opening)
	o^ = {p, base.promise_create(struct{})}
	p.opening = o
	out := base.promise_retain(o.out)
	loaded := wb.text_file_resolve(p.file)
	defer base.promise_release(loaded)
	_ = wb.sh_then(loaded, o, proc(data: rawptr, _: ^wb.Text_File, err: base.Error) {
		p := (cast(^Opening)data).pane
		if p == nil do return
		p.opening = nil
		if err != nil || p.file.model == nil {
			info := err.? or_else {}
			show_message(p, fmt.tprintf("The document could not be read: %s", info.message) if info.message != "" else "The document could not be read.")
			return
		}
		show_message(p, "")
		base.store_add(&p.watch, base.subscribe(&p.file.model.on_did_change_content, p, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {schedule(cast(^Preview_Pane)data)}))
		watch_editors(p)
		render(p)
	}, proc(data: rawptr) {
		o := cast(^Opening)data
		base.promise_resolve(o.out, struct{}{})
		base.promise_release(o.out)
		free(o, heap())
	})
	return out
}

// The panes that show something, for the callbacks that know only their input.
@(private = "file")
panes: [dynamic]^Preview_Pane

@(private = "file")
panes_add :: proc(p: ^Preview_Pane) {
	for other in panes do if other == p do return
	if panes.allocator.procedure == nil do panes.allocator = heap()
	append(&panes, p)
	forget := base.Disposable{data = p, dispose = proc(data: rawptr, _: u64) {
		for other, i in panes do if other == cast(^Preview_Pane)data {
			unordered_remove(&panes, i)
			break
		}
		if len(panes) == 0 {
			delete(panes)
			panes = nil
		}
	}}
	base.store_add(&p.store, forget)
}

// ---- Drawing

@(private = "file")
schedule :: proc(p: ^Preview_Pane) {
	if p.timer != {} || p.file == nil || p.file.model == nil do return
	p.timer = base.set_timeout(60, p, proc(data: rawptr) {
		p := cast(^Preview_Pane)data
		p.timer = {}
		render(p)
	})
}

@(private = "file")
render :: proc(p: ^Preview_Pane) {
	if p.file == nil || p.file.model == nil do return
	text := base.utf16_to_string(ec.text_model_get_value(p.file.model, .LF, allocator = context.temp_allocator), context.temp_allocator)
	schemes := [?]string{"http", "https", "mailto", "file"}
	pictures := [?]string{"file", "data"}
	options := words.Tree_Options {
		breaks = wb.sh_bool(p.w, "markdown.preview.breaks"),
		alerts = true, image_sizes = true,
		link_schemes = schemes[:], image_schemes = pictures[:],
		url_hook = {p, check_url},
	}
	options.math = true
	options.frontmatter = true
	if allowed_html.markup.elements == nil do allowed_html = words.editor_html_create(heap())
	options.allowed = &allowed_html.markup
	if !base_ui.markdown_view_set_text(p.view, text, &options) {
		show_message(p, "The document is too large for a preview.")
		return
	}
	show_message(p, "")
	collect_places(p, text)
	mark_cursor(p)
	if line, ok := p.wanted_line.?; ok {
		p.wanted_line = nil
		scroll_to_line(p, line)
	} else if p.fragment != "" {
		fragment := strings.clone(p.fragment, context.temp_allocator)
		wb.sh_assign(&p.fragment, "")
		go_to_heading(p, fragment)
	}
}

// ---- Pictures

// Links stay as they are: on_link decides about them. A picture becomes a path of a file that may be shown, or nothing.
@(private = "file")
check_url :: proc(data: rawptr, url: string, kind: words.Url_Kind, allocator := context.allocator) -> (result: string, ok: bool) {
	p := cast(^Preview_Pane)data
	if kind == .Href do return url, true
	if strings.has_prefix(url, "data:image/") do return url, true
	uri := resolve_link(p, url) or_return
	switch uri.scheme {
	case base.SCHEMAS_FILE:
		if uri.authority != "" || !in_workspace(p.w, uri) do return "", false
		path := base.uri_fs_path(uri, context.temp_allocator)
		if strings.contains_any(path, "?#") do return "", false // the document would cut them off
		return strings.concatenate({"file://", path}, allocator), true
	case "https":
		path := remote_path(p, url)
		return strings.concatenate({"file://", path}, allocator) if path != "" else "", path != ""
	}
	return "", false
}

// The file really is below a folder of the window: a symbolic link does not lead out of it.
@(private = "file")
in_workspace :: proc(w: ^wb.Workbench, uri: base.Uri) -> bool {
	workspace := w.services.workspace
	inside := base.resources_normalize_path(uri, context.temp_allocator)
	if platform.workspace_context_service_get_workspace_folder(workspace, inside) == nil do return false
	path, error := os.get_absolute_path(base.uri_fs_path(inside, context.temp_allocator), context.temp_allocator)
	if error != nil do return false
	real := real_path(path) or_return
	for folder in workspace.get_workspace(workspace.data).folders {
		root := real_path(base.uri_fs_path(folder.uri, context.temp_allocator)) or_continue
		if real == root || strings.has_prefix(real, root) && (strings.has_suffix(root, "/") || real[len(root)] == '/') do return true
	}
	return false
}

@(private = "file")
real_path :: proc(path: string) -> (real: string, ok: bool) {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	buffer := make([]u8, 1024, context.temp_allocator) // PATH_MAX of macOS
	if realpath(name, raw_data(buffer)) == nil do return
	return string(cstring(raw_data(buffer))), true
}

foreign import libc "system:System"

@(private = "file", default_calling_convention = "c")
foreign libc {
	realpath :: proc(path: cstring, resolved: [^]u8) -> cstring ---
}

// The downloaded picture, "" while it loads and when it may not.
@(private = "file")
remote_path :: proc(p: ^Preview_Pane, url: string) -> string {
	if !wb.sh_bool(p.w, REMOTE_IMAGES) || !wb.workspace_is_trusted(p.w) do return ""
	for r in p.remote do if r.url == url do return r.path
	r := wb.sh_new(Remote_Image)
	r.pane, r.url = p, wb.sh_clone(url)
	append(&p.remote, r)
	base.job_run(r, proc(data: rawptr, job: ^base.Job) {
		r := cast(^Remote_Image)data
		r.bytes, _ = image_fetch(r.url, MAX_REMOTE_IMAGE, 30 * time.Second, job)
	}, proc(data: rawptr, _: bool) {
		r := cast(^Remote_Image)data
		r.done = true
		if r.pane != nil && len(r.bytes) > 0 do write_picture(r)
		delete(r.bytes, heap())
		r.bytes = nil
		if r.pane == nil {
			remote_free(r)
			return
		}
		if r.path == "" do return
		base_ui.markdown_view_invalidate(r.pane.view)
		schedule(r.pane)
	})
	return ""
}

@(private = "file")
write_picture :: proc(r: ^Remote_Image) {
	file, error := os.create_temp_file("", "hypercode-picture-*")
	if error != nil do return
	path := wb.sh_clone(os.name(file))
	_, error = os.write(file, r.bytes)
	os.close(file)
	if error == nil {
		r.path = path
		return
	}
	os.remove(path)
	wb.sh_drop(path)
}

@(private = "file")
remote_free :: proc(r: ^Remote_Image) {
	if r.path != "" {
		os.remove(r.path)
		wb.sh_drop(r.path)
	}
	wb.sh_drop(r.url)
	free(r, heap())
}

@(private = "file")
remote_clear :: proc(p: ^Preview_Pane) {
	for r in p.remote {
		r.pane = nil
		if r.done do remote_free(r)
	}
	clear(&p.remote)
}

// ---- Links

// Relative to the document; a path with a leading slash starts at the folder of the workspace. In the temp allocator.
@(private = "file")
resolve_link :: proc(p: ^Preview_Pane, url: string) -> (uri: base.Uri, ok: bool) {
	if p.input == nil do return
	colon, slash := strings.index_byte(url, ':'), strings.index_any(url, "/?#")
	if colon > 0 && (slash < 0 || colon < slash) do return base.uri_parse(url, allocator = context.temp_allocator)
	if strings.has_prefix(url, "//") do return
	parsed := base.uri_parse(url, allocator = context.temp_allocator) or_return // decodes the path; its scheme means nothing
	path := parsed.path
	document := p.input.uri
	if document.scheme != base.SCHEMAS_FILE do return
	folder := base.resources_dirname(document, context.temp_allocator)
	if strings.has_prefix(url, "/") {
		if root := platform.workspace_context_service_get_workspace_folder(p.w.services.workspace, document); root != nil do folder = root.uri
	}
	path = strings.trim_left(path, "/")
	uri = base.resources_join_path(folder, path, allocator = context.temp_allocator) if path != "" else document
	uri.fragment, uri.query = parsed.fragment, ""
	return uri, true
}

@(private = "file")
on_link :: proc(data: rawptr, link: string, e: ^dom.Event) {
	p := cast(^Preview_Pane)data
	if strings.has_prefix(link, "#") {
		decoded := base.uri_parse(link, allocator = context.temp_allocator)
		go_to_heading(p, decoded.fragment)
		return
	}
	uri, ok := resolve_link(p, link)
	if !ok do return
	switch uri.scheme {
	case base.SCHEMAS_FILE:
		to_side := e != nil && (e.alt_key || e.button == 1)
		name := strings.to_lower(base_name(uri), context.temp_allocator)
		markdown := ec.language_service_guess_language_id_by_filepath_or_first_line(p.w.editor_services.languages, uri) == "markdown" || strings.has_suffix(name, ".md")
		target := uri
		target.fragment = ""
		if markdown && wb.sh_string(p.w, "markdown.preview.openMarkdownLinks", "inPreview") == "inPreview" {
			if base.resources_is_equal(target, p.input.uri) do go_to_heading(p, uri.fragment)
			else do show_preview(p.w, target, {to_side = to_side}, p.input.locked, uri.fragment)
			return
		}
		selection, _ := platform.extract_selection(uri)
		range: Maybe(ec.Range)
		if s, has := selection.?; has {
			column := max(s.start_column, 1)
			range = ec.Range{s.start_line_number, column, s.start_line_number, column}
		}
		open_at(p.w, target, range, {to_side = to_side})
	case "http", "https", "mailto":
		confirm_external(p.w, link)
	}
}

@(private = "file")
External :: struct {
	window: int,
	link:   string, // owned
}

@(private = "file")
confirm_external :: proc(w: ^wb.Workbench, link: string) {
	x := wb.sh_new(External)
	x^ = {w.id, wb.sh_clone(link)}
	p := w.services.dialog.confirm(w.services.dialog.data, {
		base_options = {type = .Info, message = "Do you want Hypercode to open the external website?" if !strings.has_prefix(link, "mailto:") else "Do you want Hypercode to open your mail program?", detail = link},
		primary_button = "&&Open",
	})
	defer base.promise_release(p)
	_ = wb.sh_then(p, x, proc(data: rawptr, r: platform.Confirmation_Result, err: base.Error) {
		x := cast(^External)data
		w := wb.application_get_window(x.window)
		if w == nil || err != nil || !r.confirmed do return
		base.promise_release(platform.opener_service_open(w.services.opener, x.link, {from_user_gesture = true, open_external = true, skip_validation = true}))
	}, proc(data: rawptr) {
		x := cast(^External)data
		wb.sh_drop(x.link)
		free(x, heap())
	})
}

// ---- Headings

@(private = "file")
go_to_heading :: proc(p: ^Preview_Pane, fragment: string) {
	if p.view.tree == nil {
		wb.sh_assign(&p.fragment, fragment)
		return
	}
	if fragment == "" {
		dom.set_scroll_top(p.element, 0)
		return
	}
	wanted := slug_of(fragment)
	seen := make(map[string]int, context.temp_allocator)
	tree := p.view.tree
	found: words.Node_Id
	visit :: proc(tree: ^words.Tree, id: words.Node_Id, wanted: string, seen: ^map[string]int, found: ^words.Node_Id) {
		for child := tree.nodes[id].first; child != 0 && found^ == 0; child = tree.nodes[child].next {
			if tree.nodes[child].kind != .Heading {
				visit(tree, child, wanted, seen, found)
				continue
			}
			b := strings.builder_make(context.temp_allocator)
			node_text(tree, child, &b)
			slug := slug_of(strings.to_string(b))
			count := seen[slug]
			seen[slug] = count + 1
			if count > 0 do slug = fmt.tprintf("%s-%d", slug, count)
			if slug == wanted do found^ = child
		}
	}
	visit(tree, tree.root, wanted, &seen, &found)
	if found == 0 do return
	if view := p.view.views[found]; view != nil {
		y := dom.get_bounding_client_rect(view.element).y - dom.get_bounding_client_rect(p.content).y
		dom.set_scroll_top(p.element, max(y - 8, 0))
	}
}

@(private = "file")
node_text :: proc(tree: ^words.Tree, id: words.Node_Id, b: ^strings.Builder) {
	node := &tree.nodes[id]
	strings.write_string(b, node.text)
	if node.kind == .Soft_Break do strings.write_byte(b, ' ')
	for child := node.first; child != 0; child = tree.nodes[child].next do node_text(tree, child, b)
}

// The id that GitHub gives to a heading.
@(private = "file")
slug_of :: proc(text: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in strings.trim_space(text) {
		switch {
		case r == ' ' || r == '\t': strings.write_byte(&b, '-')
		case r == '-' || r == '_' || unicode.is_letter(r) || unicode.is_digit(r) || unicode.is_combining(r): strings.write_rune(&b, unicode.to_lower(r))
		}
	}
	return strings.to_string(b)
}

// ---- Lines and places

@(private = "file")
collect_places :: proc(p: ^Preview_Pane, text: string) {
	clear(&p.places)
	if p.marked != nil do p.marked = nil
	starts := make([dynamic]int, context.temp_allocator) // of the lines, in bytes
	append(&starts, 0)
	for i in 0 ..< len(text) do if text[i] == '\n' do append(&starts, i + 1)
	p.line_count = len(starts)
	Walk :: struct {
		p:      ^Preview_Pane,
		starts: []int,
		line:   int, // of the last place; the sources grow in the order of the document
	}
	visit :: proc(w: ^Walk, id: words.Node_Id) {
		tree := w.p.view.tree
		for child := tree.nodes[id].first; child != 0; child = tree.nodes[child].next {
			node := &tree.nodes[child]
			view := w.p.view.views[child]
			if view != nil && view.element.kind == .Element {
				dom.remove_class(view.element, "code-active-line")
				if node.source != {} && node.kind != .Footnotes && node.kind != .Footnote {
					line := max(w.line, 0)
					for line + 1 < len(w.starts) && w.starts[line + 1] <= node.source[0] do line += 1
					if line > w.line {
						w.line = line
						append(&w.p.places, Place{f64(line), view.element})
					}
				}
			}
			if node.kind != .Footnotes do visit(w, child)
		}
	}
	walk := Walk{p, starts[:], -1}
	visit(&walk, p.view.tree.root)
}

@(private = "file")
place_y :: proc(p: ^Preview_Pane, i: int) -> f64 {
	if i >= len(p.places) do return dom.get_bounding_client_rect(p.content).h
	return dom.get_bounding_client_rect(p.places[i].element).y - dom.get_bounding_client_rect(p.content).y
}

@(private = "file")
place_line :: proc(p: ^Preview_Pane, i: int) -> f64 {return p.places[i].line if i < len(p.places) else f64(p.line_count)}

// Between two blocks the lines are spread evenly.
@(private = "file")
line_to_y :: proc(p: ^Preview_Pane, line: f64) -> f64 {
	if len(p.places) == 0 do return 0
	low, high := 0, len(p.places) // the last place at or before the line
	for high - low > 1 {
		middle := (low + high) / 2
		if p.places[middle].line <= line do low = middle
		else do high = middle
	}
	from, to := place_line(p, low), place_line(p, low + 1)
	top := place_y(p, low)
	if line < from do return top * line / max(from, 1)
	return top + (place_y(p, low + 1) - top) * clamp((line - from) / max(to - from, 1), 0, 1)
}

@(private = "file")
y_to_line :: proc(p: ^Preview_Pane, y: f64) -> f64 {
	if len(p.places) == 0 do return 0
	low, high := 0, len(p.places)
	for high - low > 1 {
		middle := (low + high) / 2
		if place_y(p, middle) <= y do low = middle
		else do high = middle
	}
	top, bottom := place_y(p, low), place_y(p, low + 1)
	from, to := place_line(p, low), place_line(p, low + 1)
	if y < top do return from * max(y, 0) / max(top, 1)
	return from + (to - from) * clamp((y - top) / max(bottom - top, 1), 0, 1)
}

@(private = "file")
line_at_top :: proc(p: ^Preview_Pane) -> f64 {
	top := dom.scroll_top(p.element)
	return y_to_line(p, top) if top > 0 else 0
}

@(private = "file")
scroll_to_line :: proc(p: ^Preview_Pane, line: f64) {
	p.quiet_until = time.tick_add(time.tick_now(), SYNC_PAUSE)
	dom.set_scroll_top(p.element, line_to_y(p, line) if line > 0 else 0)
}

// ---- Scrolling together

@(private = "file")
is_quiet :: proc(until: time.Tick) -> bool {return until != {} && time.tick_diff(time.tick_now(), until) > 0}

@(private = "file")
shows_document :: proc(p: ^Preview_Pane, e: ^eb.Code_Editor) -> bool {return p.file != nil && p.file.model != nil && code_editor_model(e) == p.file.model}

@(private = "file")
watch_editors :: proc(p: ^Preview_Pane) {
	base.store_clear(&p.editors)
	if p.file == nil || p.file.model == nil do return
	first: ^eb.Code_Editor
	for e in eb.code_editor_service_list_code_editors(p.w.editor_services.code_editors) {
		if !shows_document(p, e) do continue
		if first == nil do first = e
		base.store_add(&p.editors, base.subscribe(&e.on_did_scroll_change, p, proc(data: rawptr, event: ec.Scroll_Event) {
			p := cast(^Preview_Pane)data
			if !event.scroll_top_changed || is_quiet(p.editor_quiet) do return
			if !wb.sh_bool(p.w, "markdown.preview.scrollPreviewWithEditor", true) do return
			// The one that the user looks at
			scrolled: ^eb.Code_Editor
			for e in eb.code_editor_service_list_code_editors(p.w.editor_services.code_editors) {
				if shows_document(p, e) && (scrolled == nil || e == p.w.editors.active_code_editor(p.w.editors.data)) do scrolled = e
			}
			if scrolled != nil do scroll_to_line(p, editor_line(scrolled))
		}))
		base.store_add(&p.editors, base.subscribe(&e.on_did_change_cursor_position, p, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {mark_cursor(cast(^Preview_Pane)data)}))
	}
	if first != nil && len(p.places) == 0 && p.wanted_line == nil && p.fragment == "" do p.wanted_line = editor_line(first)
	mark_cursor(p)
}

// The line at the top of an editor, from 0, with the part of it that is out of sight.
@(private = "file")
editor_line :: proc(e: ^eb.Code_Editor) -> f64 {
	ranges := eb.code_editor_get_visible_ranges(e, context.temp_allocator)
	if len(ranges) == 0 do return 0
	line := ranges[0].start_line_number
	top, next := eb.code_editor_get_top_for_line_number(e, line), eb.code_editor_get_top_for_line_number(e, line + 1)
	part := clamp((eb.code_editor_get_scroll_top(e) - top) / (next - top), 0, 1) if next > top else 0
	return f64(line - 1) + part
}

@(private = "file")
scroll_editors :: proc(p: ^Preview_Pane) {
	if is_quiet(p.quiet_until) || p.file == nil || p.file.model == nil do return
	if !wb.sh_bool(p.w, "markdown.preview.scrollEditorWithPreview", true) do return
	at := line_at_top(p)
	line := int(at) + 1
	p.editor_quiet = time.tick_add(time.tick_now(), SYNC_PAUSE)
	for e in eb.code_editor_service_list_code_editors(p.w.editor_services.code_editors) {
		if !shows_document(p, e) do continue
		line = clamp(line, 1, ec.text_model_get_line_count(p.file.model))
		top, next := eb.code_editor_get_top_for_line_number(e, line), eb.code_editor_get_top_for_line_number(e, line + 1)
		eb.code_editor_set_scroll_top(e, top + max(next - top, 0) * (at - f64(int(at))))
	}
}

@(private = "file")
mark_cursor :: proc(p: ^Preview_Pane) {
	if p.marked != nil do dom.remove_class(p.marked, "code-active-line")
	p.marked = nil
	if len(p.places) == 0 || !wb.sh_bool(p.w, "markdown.preview.markEditorSelection", true) do return
	for e in eb.code_editor_service_list_code_editors(p.w.editor_services.code_editors) {
		if !shows_document(p, e) do continue
		position, ok := eb.code_editor_get_position(e).?
		if !ok do continue
		for place in p.places {
			if place.line > f64(position.line_number - 1) do break
			p.marked = place.element
		}
		if p.marked != nil do dom.add_class(p.marked, "code-active-line")
		return
	}
}
