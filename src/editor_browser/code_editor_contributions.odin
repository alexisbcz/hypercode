// Ported from vscode/src/vs/editor/browser/widget/codeEditor/codeEditorContributions.ts (MIT)
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:slice"
import "hc:base"
import ec "hc:editor_common"

// The features of one editor and when they come to life. Part of Code_Editor.
Code_Editor_Contributions :: struct {
	editor:                 ^Code_Editor,
	instances:              base.Js_Map(string, ec.Editor_Contribution), // the ids are borrowed from the registry
	pending:                [dynamic]Editor_Contribution_Description, // not yet instantiated
	finished_instantiation: [Editor_Contribution_Instantiation]bool,
	idle_callbacks:         [3]base.Disposable,
}

// The ids must live as long as the editor. Creates the eager contributions.
@(private)
code_editor_contributions_initialize :: proc(c: ^Code_Editor_Contributions, editor: ^Code_Editor, contributions: []Editor_Contribution_Description) {
	c.editor = editor
	c.pending.allocator = runtime.heap_allocator()
	base.js_map_init(&c.instances, runtime.heap_allocator())
	for desc in contributions {
		if has_pending(c, desc.id) {
			err := base.error_format(.Error, "Cannot have two contributions with the same id %s", desc.id, allocator = context.temp_allocator)
			base.on_unexpected_error(err)
			continue
		}
		append(&c.pending, desc)
	}

	instantiate_some(c, .Eager)

	// After_First_Render
	// - these extensions will be instantiated at the latest 50ms after the first render.
	// - but if there is idle time, we will instantiate them sooner.
	c.idle_callbacks[0] = base.run_when_global_idle(c, proc(data: rawptr, _: base.Idle_Deadline) {
		instantiate_some(cast(^Code_Editor_Contributions)data, .After_First_Render)
	})
	// Before_First_Interaction
	// - these extensions will be instantiated at the latest before a mouse or a keyboard event.
	// - but if there is idle time, we will instantiate them sooner.
	c.idle_callbacks[1] = base.run_when_global_idle(c, proc(data: rawptr, _: base.Idle_Deadline) {
		instantiate_some(cast(^Code_Editor_Contributions)data, .Before_First_Interaction)
	})
	// Eventually
	// - these extensions will only be instantiated when there is idle time.
	// - since there is no guarantee that there will ever be idle time, we set a timeout of 5s here.
	c.idle_callbacks[2] = base.run_when_global_idle(c, proc(data: rawptr, _: base.Idle_Deadline) {
		instantiate_some(cast(^Code_Editor_Contributions)data, .Eventually)
	}, 5000)
}

@(private)
code_editor_contributions_destroy :: proc(c: ^Code_Editor_Contributions) {
	for &d in c.idle_callbacks do base.dispose(&d)
	clear(&c.pending)
	for {
		cursor: base.Js_Map_Cursor
		id, contribution, ok := base.js_map_next(&c.instances, &cursor)
		if !ok do break
		base.js_map_delete(&c.instances, id) // so that nobody finds it any more
		if contribution.dispose != nil do contribution.dispose(contribution.data)
	}
	base.js_map_destroy(&c.instances)
	delete(c.pending)
	c.pending = {}
	c.instances = {}
}

// Owned by the caller, like the states in it.
@(private)
code_editor_contributions_save_view_state :: proc(c: ^Code_Editor_Contributions, allocator := context.allocator) -> []ec.Contribution_State {
	out := make([dynamic]ec.Contribution_State, allocator)
	cursor: base.Js_Map_Cursor
	for id, contribution in base.js_map_next(&c.instances, &cursor) {
		if contribution.save_view_state == nil do continue
		append(&out, ec.Contribution_State{fmt.aprint(id, allocator = allocator), contribution.save_view_state(contribution.data, allocator)})
	}
	return out[:]
}

@(private)
code_editor_contributions_restore_view_state :: proc(c: ^Code_Editor_Contributions, states: []ec.Contribution_State) {
	for id in base.js_map_keys(&c.instances, context.temp_allocator) {
		contribution, ok := base.js_map_get(&c.instances, id)
		if !ok || contribution.restore_view_state == nil do continue
		state: base.Js_Value
		for s in states do if s.id == id do state = s.state
		contribution.restore_view_state(contribution.data, state)
	}
}

// Creates the contribution if it is still pending.
@(private)
code_editor_contributions_get :: proc(c: ^Code_Editor_Contributions, id: string) -> (contribution: ec.Editor_Contribution, ok: bool) {
	instantiate_by_id(c, id)
	return base.js_map_get(&c.instances, id)
}

// This is called very often by the editor!
@(private)
code_editor_contributions_on_before_interaction_event :: proc(c: ^Code_Editor_Contributions) {
	instantiate_some(c, .Before_First_Interaction)
}

@(private)
code_editor_contributions_on_after_model_attached :: proc(c: ^Code_Editor_Contributions) -> base.Disposable {
	return base.run_when_global_idle(c, proc(data: rawptr, _: base.Idle_Deadline) {
		instantiate_some(cast(^Code_Editor_Contributions)data, .After_First_Render)
	}, 50)
}

@(private = "file")
has_pending :: proc(c: ^Code_Editor_Contributions, id: string) -> bool {
	for desc in c.pending do if desc.id == id do return true
	return false
}

@(private = "file")
instantiate_some :: proc(c: ^Code_Editor_Contributions, instantiation: Editor_Contribution_Instantiation) {
	if c.finished_instantiation[instantiation] do return // already done with this instantiation!
	c.finished_instantiation[instantiation] = true
	for desc in slice.clone(c.pending[:], context.temp_allocator) {
		if desc.instantiation == instantiation do instantiate_by_id(c, desc.id)
	}
}

@(private = "file")
instantiate_by_id :: proc(c: ^Code_Editor_Contributions, id: string) {
	for desc, i in c.pending do if desc.id == id {
		ordered_remove(&c.pending, i)
		context.allocator = runtime.heap_allocator()
		instance := desc.create(c.editor)
		base.js_map_set(&c.instances, desc.id, instance)
		if instance.restore_view_state != nil && desc.instantiation != .Eager {
			fmt.eprintfln("Editor contribution '%s' should be eager instantiated because it uses save_view_state / restore_view_state.", desc.id)
		}
		return
	}
}
