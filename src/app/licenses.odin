package app

import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

// "Open Source Licenses" of the Help menu: a document that is part of the program, shown in the Markdown preview.
// scripts/gen/licenses.py writes it from the license files of the projects.
@(private = "file")
LICENSES := #load("../../assets/app/licenses.md", string)

@(private = "file")
SCHEME :: "hypercode-licenses"
@(private = "file")
ADDRESS :: SCHEME + ":/Open Source Licenses.md"
@(private = "file")
PREVIEW :: "vscode.markdown.preview.editor" // of wb_language

@(private)
register_licenses :: proc() {
	help := [?]platform.Action2_Menu{{id = platform.MENU_MENUBAR_HELP_MENU, group = "4_legal", order = 1}}
	wb.register_command({
		id = "hypercode.showLicenses", title = "Open Source Licenses", category = "Help", palette = true, menus = help[:],
		run = proc(_: rawptr, w: ^wb.Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
			show_licenses(w)
			return nil
		},
	})
	wb.register_feature({id = "app.licenses", phase = .Ready, create = proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
		d := wb.sh_new(base.Disposable)
		d^ = wb.text_files_register_content_provider(wb.editors_of(w).files, SCHEME, {provide = proc(_: rawptr, _: ^wb.Workbench, _: base.Uri) -> ^base.Promise(string16) {
			text := base.string_to_utf16(LICENSES, wb.sh_heap())
			return base.promise_resolved(text, proc(text: string16) {delete(text, wb.sh_heap())})
		}})
		return d
	}, destroy = proc(instance: rawptr) {
		d := cast(^base.Disposable)instance
		base.dispose(d)
		free(d, wb.sh_heap())
	}})
}

@(private = "file")
show_licenses :: proc(w: ^wb.Workbench) {
	uri, ok := base.uri_parse(strings.clone(ADDRESS, context.temp_allocator), allocator = context.temp_allocator)
	if !ok || w.editors.open == nil do return
	untyped := platform.Untyped_Editor_Input{resource = uri}
	untyped.options.override = PREVIEW
	untyped.options.pinned = true
	p := w.editors.open(w.editors.data, untyped, .Active_Group)
	defer base.promise_release(p)
	_ = base.promise_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		if window := wb.application_get_window(int(uintptr(data))); window != nil && err != nil do wb.sh_report(window, err)
	})
}
