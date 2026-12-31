// Ported from vscode/src/vs/base/browser/domStylesheets.ts (MIT)
// A global stylesheet applies to every registered window (upstream clones it into each one). Main thread only.
package base_ui

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"

@(private = "file")
MAX_WIDGET_STYLES :: 128

@(private = "file")
Widget_Style :: struct {
	name, css: string,
}

// Filled before main(), so it cannot allocate.
@(private = "file")
widget_styles: [MAX_WIDGET_STYLES]Widget_Style
@(private = "file")
widget_style_count: int

// The one way to add a widget's CSS. Call it from an @(init) procedure next to the constant:
//   @(init, private = "file") register :: proc "contextless" () {register_widget_css("list", LIST_CSS)}
// `css` must be a constant. Sheets cascade in the order of their names, whatever the order of the @(init) procedures.
register_widget_css :: proc "contextless" (name, css: string) {
	if widget_style_count == MAX_WIDGET_STYLES do runtime.panic_contextless("base_ui: raise MAX_WIDGET_STYLES")
	i := widget_style_count
	for i > 0 && widget_styles[i - 1].name > name {
		widget_styles[i] = widget_styles[i - 1]
		i -= 1
	}
	widget_styles[i] = {name, css}
	widget_style_count += 1
}

@(private = "file")
global_sheets: [dynamic]^dom.Sheet
@(private = "file")
widget_sheets_ready: bool
@(private = "file")
shared_sheet: ^dom.Sheet

@(private = "file")
add_global :: proc(css: string) -> ^dom.Sheet {
	if global_sheets.allocator.procedure == nil do global_sheets.allocator = runtime.heap_allocator()
	sheet := dom.sheet_create(css)
	append(&global_sheets, sheet)
	for w in get_windows() do dom.add_sheet(w.doc.root, sheet)
	return sheet
}

// Called by register_window: adds the widgets' CSS and all other global sheets to `doc`.
@(private)
install_global_stylesheets :: proc(doc: ^dom.Document) {
	if !widget_sheets_ready {
		widget_sheets_ready = true
		for s in widget_styles[:widget_style_count] do add_global(s.css)
	}
	for sheet in global_sheets do dom.add_sheet(doc.root, sheet)
}

is_global_stylesheet :: proc(sheet: ^dom.Sheet) -> bool {
	return slice.contains(global_sheets[:], sheet)
}

// `container` nil: a global sheet, for all windows. Otherwise a sheet for the document or shadow root around `container`.
// With a `store` the sheet is destroyed with it; without one the caller destroys it with destroy_style_sheet.
create_style_sheet :: proc(container: ^dom.Node = nil, css := "", store: ^base.Disposable_Store = nil) -> ^dom.Sheet {
	sheet: ^dom.Sheet
	if container == nil {
		sheet = add_global(css)
	} else {
		root := get_shadow_root(container)
		sheet = dom.sheet_create(css)
		dom.add_sheet(root if root != nil else container.doc.root, sheet)
	}
	if store != nil do base.store_add(store, base.to_disposable(sheet, proc(data: rawptr) {destroy_style_sheet(cast(^dom.Sheet)data)}))
	return sheet
}

destroy_style_sheet :: proc(sheet: ^dom.Sheet) {
	if i, ok := slice.linear_search(global_sheets[:], sheet); ok do ordered_remove(&global_sheets, i)
	if sheet == shared_sheet do shared_sheet = nil
	dom.sheet_destroy(sheet)
}

@(private = "file")
get_shared_sheet :: proc() -> ^dom.Sheet {
	if shared_sheet == nil do shared_sheet = create_style_sheet()
	return shared_sheet
}

// `sheet` nil: the shared global sheet.
create_css_rule :: proc(selector, css_text: string, sheet: ^dom.Sheet = nil) {
	if css_text == "" do return
	rule := strings.concatenate({selector, " {", css_text, "}"}, context.temp_allocator)
	dom.sheet_insert_rule(sheet if sheet != nil else get_shared_sheet(), rule, 0)
}

// Removes the rules made by create_css_rule whose selector contains `rule_name`.
remove_css_rules_containing_selector :: proc(rule_name: string, sheet: ^dom.Sheet = nil) {
	s := sheet if sheet != nil else get_shared_sheet()
	for i := dom.sheet_rule_count(s) - 1; i >= 0; i -= 1 {
		text := strings.trim_left_space(dom.sheet_rule_text(s, i))
		brace := strings.index_byte(text, '{')
		if brace < 0 || text[0] == '@' do continue
		if strings.contains(text[:brace], rule_name) do dom.sheet_delete_rule(s, i)
	}
}
