// Ported from vscode/src/vs/editor/contrib/quickAccess/browser/editorNavigationQuickAccess.ts (MIT)
package editor_contrib

import "core:fmt"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

Quick_Access_Text_Editor_Context :: struct {
	p:           ^Editor_Navigation_Quick_Access,
	editor:      ^eb.Code_Editor, // the active editor; nil once it is disposed
	// The view state the editor had before quick access opened, or since the cursor moved.
	view_state:  Maybe(ec.Code_Editor_View_State),
	// The rest is private.
	ref:         Lf_Editor_Ref,
	provided:    base.Disposable,
	store:       base.Disposable_Store,
	is_restored: bool,
}

Goto_Location_Options :: struct {
	range:              ec.Range,
	key_mods:           pui.Key_Mods,
	force_side_by_side: bool,
	preserve_focus:     bool,
}

// The base of quick access providers that navigate in the active editor, with decorations for where they go ("Go to line", "Go to
// symbol"). Embed it as the first field; editor_navigation_quick_access_provider makes the provider.
Editor_Navigation_Quick_Access :: struct {
	services:                       ^platform.Services,
	data:                           rawptr, // for the owner
	can_accept_in_background:       bool,

	// Editor access, for the owner. For a diff editor this is its modified editor.
	get_active_text_editor_control: proc(p: ^Editor_Navigation_Quick_Access) -> ^eb.Code_Editor, // may return nil
	on_did_active_editor_change:    ^base.Emitter(struct{}), // optional

	// Optional: opens somewhere else than in the active editor. Default: editor_navigation_quick_access_goto_location.
	goto_location:                  proc(p: ^Editor_Navigation_Quick_Access, ctx: ^Quick_Access_Text_Editor_Context, options: Goto_Location_Options),
	// Optional: whether it can operate on this editor
	can_provide_with_text_editor:   proc(p: ^Editor_Navigation_Quick_Access, editor: ^eb.Code_Editor) -> bool,
	// Fill the picker, with an editor and without. The result is disposed when the picker closes or the active editor changes.
	provide_with_text_editor:       proc(p: ^Editor_Navigation_Quick_Access, ctx: ^Quick_Access_Text_Editor_Context, picker: ^pui.Quick_Pick, token: base.Cancellation_Token, options: ^pui.Quick_Access_Run_Options) -> base.Disposable,
	provide_without_text_editor:    proc(p: ^Editor_Navigation_Quick_Access, picker: ^pui.Quick_Pick, token: base.Cancellation_Token) -> base.Disposable,
	// Optional: frees the owner
	dispose:                        proc(p: ^Editor_Navigation_Quick_Access),
}

editor_navigation_quick_access_provider :: proc(p: ^Editor_Navigation_Quick_Access) -> pui.Quick_Access_Provider {
	return {data = p, provide = provide, dispose = proc(data: rawptr) {
		p := cast(^Editor_Navigation_Quick_Access)data
		if p.dispose != nil do p.dispose(p)
	}}
}

@(private = "file")
Navigation_Session :: struct {
	p:        ^Editor_Navigation_Quick_Access,
	picker:   ^pui.Quick_Pick,
	token:    base.Cancellation_Token, // retained
	listener: base.Disposable,
	current:  base.Disposable, // of the active editor
}

@(private = "file")
provide :: proc(data: rawptr, picker: ^pui.Quick_Pick, token: base.Cancellation_Token, options: ^pui.Quick_Access_Run_Options) -> base.Disposable {
	p := cast(^Editor_Navigation_Quick_Access)data
	s := new_clone(Navigation_Session{p = p, picker = picker, token = base.cancellation_token_retain(token)}, lf_heap())

	// Apply options if any
	picker.can_accept_in_background = p.can_accept_in_background

	// Disable filtering & sorting, we control the results
	picker.match_on_label, picker.match_on_description, picker.match_on_detail, picker.sort_by_label = false, false, false, false

	// Provide based on current active editor
	s.current = provide_for_active_editor(s, options)

	// Re-create whenever the active editor changes
	if p.on_did_active_editor_change != nil do s.listener = base.subscribe(p.on_did_active_editor_change, s, proc(data: rawptr, _: struct{}) {
		s := cast(^Navigation_Session)data
		base.dispose(&s.current)
		s.current = provide_for_active_editor(s, nil)
	})
	return base.to_disposable(s, proc(data: rawptr) {
		s := cast(^Navigation_Session)data
		base.dispose(&s.listener)
		base.dispose(&s.current)
		base.cancellation_token_release(s.token)
		lf_free_later(s)
	})
}

@(private = "file")
provide_for_active_editor :: proc(s: ^Navigation_Session, options: ^pui.Quick_Access_Run_Options) -> base.Disposable {
	p := s.p
	editor := p.get_active_text_editor_control(p)
	if editor == nil || p.can_provide_with_text_editor != nil && !p.can_provide_with_text_editor(p, editor) {
		return p.provide_without_text_editor(p, s.picker, s.token)
	}

	ctx := new(Quick_Access_Text_Editor_Context, lf_heap())
	ctx.p, ctx.editor = p, editor
	ctx.store.items.allocator = lf_heap()
	ctx.ref.editor = editor
	ctx.ref.listener = base.subscribe(&editor.on_did_dispose, ctx, proc(data: rawptr, _: struct{}) {
		ctx := cast(^Quick_Access_Text_Editor_Context)data
		ctx.editor, ctx.ref.editor = nil, nil
	})

	// Restore any view state if this picker was closed without actually going to a line.
	// Remember view state and update it when the cursor position changes even later because it could be that the user has
	// configured quick access to remain open when focus is lost and we always want to restore the current location.
	ctx.view_state = eb.code_editor_save_view_state(editor, lf_heap())
	base.store_add(&ctx.store, base.subscribe(&editor.on_did_change_cursor_position, ctx, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
		ctx := cast(^Quick_Access_Text_Editor_Context)data
		free_view_state(ctx)
		ctx.view_state = eb.code_editor_save_view_state(ctx.editor, lf_heap())
	}))
	base.store_add(&ctx.store, base.cancellation_token_on_cancellation_requested(s.token, ctx, proc(data: rawptr, _: struct{}) {
		ctx := cast(^Quick_Access_Text_Editor_Context)data
		if ctx.is_restored do return
		ctx.is_restored = true
		quick_access_context_restore_view_state(ctx)
	}))

	// Ask for entries
	ctx.provided = p.provide_with_text_editor(p, ctx, s.picker, s.token, options)
	return base.to_disposable(ctx, proc(data: rawptr) {
		ctx := cast(^Quick_Access_Text_Editor_Context)data
		base.store_destroy(&ctx.store)
		editor_navigation_quick_access_clear_decorations(ctx)
		base.dispose(&ctx.provided)
		lf_editor_ref_destroy(&ctx.ref)
		ctx.editor = nil
		free_view_state(ctx)
		lf_free_later(ctx)
	})
}

@(private = "file")
free_view_state :: proc(ctx: ^Quick_Access_Text_Editor_Context) {
	if state, ok := &ctx.view_state.?; ok do ec.code_editor_view_state_destroy(state, lf_heap())
	ctx.view_state = nil
}

quick_access_context_restore_view_state :: proc(ctx: ^Quick_Access_Text_Editor_Context) {
	state, ok := &ctx.view_state.?
	if !ok || ctx.editor == nil || ctx.editor != ctx.p.get_active_text_editor_control(ctx.p) do return
	copied := state^ // Restoring moves the cursor, which replaces the state.
	ctx.view_state = nil
	eb.code_editor_restore_view_state(ctx.editor, &copied)
	ec.code_editor_view_state_destroy(&copied, lf_heap())
}

// Calls the owner's `goto_location` or the default one.
@(private)
navigation_goto :: proc(ctx: ^Quick_Access_Text_Editor_Context, options: Goto_Location_Options) {
	if ctx.p.goto_location != nil do ctx.p.goto_location(ctx.p, ctx, options)
	else do editor_navigation_quick_access_goto_location(ctx, options)
}

editor_navigation_quick_access_goto_location :: proc(ctx: ^Quick_Access_Text_Editor_Context, options: Goto_Location_Options) {
	editor := ctx.editor
	if editor == nil do return
	eb.code_editor_set_selection(editor, options.range, "code.jump")
	eb.code_editor_reveal_range_in_center(editor, options.range, .Smooth)
	if !options.preserve_focus do eb.code_editor_focus(editor)

	if model := eb.code_editor_get_model(editor); model != nil {
		line := lf_utf8(ec.text_model_get_line_content(model, options.range.start_line_number))
		ui.aria_status(fmt.tprintf("Line %d, column %d: %s", options.range.start_line_number, options.range.start_column, line))
	}
}

// Decorations Utils ----------------------------------------------------------------------------------------------------

// One quick access shows at a time.
@(private = "file")
range_highlight: struct {
	ctx:         ^Quick_Access_Text_Editor_Context,
	decorations: eb.Editor_Decorations_Collection,
}

// Replaces the old ones.
editor_navigation_quick_access_add_decorations :: proc(ctx: ^Quick_Access_Text_Editor_Context, range: ec.Range) {
	if ctx.editor == nil do return
	if range_highlight.ctx != ctx {
		if range_highlight.ctx != nil do editor_navigation_quick_access_clear_decorations(range_highlight.ctx)
		range_highlight.ctx = ctx
		range_highlight.decorations = {editor = ctx.editor}
	}
	// highlight the entire line on the range
	line := ec.Model_Decoration_Options{description = "quick-access-range-highlight", class_name = "rangeHighlight", is_whole_line = true}
	// also add overview ruler highlight
	ruler := ec.Model_Decoration_Overview_Ruler_Options{color = platform.theme_color_from_id(ec.OVERVIEW_RULER_RANGE_HIGHLIGHT), position = .Full}
	overview := ec.Model_Decoration_Options{description = "quick-access-range-highlight-overview", overview_ruler = &ruler}
	eb.editor_decorations_collection_set(&range_highlight.decorations, {{range = range, options = &line}, {range = range, options = &overview}})
}

editor_navigation_quick_access_clear_decorations :: proc(ctx: ^Quick_Access_Text_Editor_Context) {
	if range_highlight.ctx != ctx do return
	if ctx.editor != nil do eb.editor_decorations_collection_clear(&range_highlight.decorations)
	eb.code_editor_decorations_collection_destroy(&range_highlight.decorations)
	range_highlight = {}
}

// Upstream registers nothing here. Who owns the active editor (the workbench) embeds Goto_Line_Quick_Access,
// Goto_Symbol_Quick_Access and Editor_Commands_Quick_Access and registers them with pui.quick_access_register_provider.
@(private)
register_quick_access :: proc() {}
