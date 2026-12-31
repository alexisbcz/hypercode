// Ported from vscode/src/vs/platform/actionWidget/common/actionWidget.ts (MIT)
package platform

// Actions to offer, e.g. the quick fixes for a place in a document. `destroy` is optional.
Action_Set :: struct($T: typeid) {
	valid_actions: []T,
	all_actions:   []T,
	has_auto_fix:  bool,
	has_ai_fix:    bool,
	all_ai_fixes:  bool,
	data:          rawptr,
	destroy:       proc(data: rawptr),
}

action_set_destroy :: proc(s: ^Action_Set($T)) {
	if s.destroy != nil do s.destroy(s.data)
	s^ = {}
}
