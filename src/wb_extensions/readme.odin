// The README on the details page. The same rules as in the Markdown preview: a document cannot act by itself. Commands never run, links that
// leave are confirmed first, pictures come from the folder of the extension; from the network only when the user has switched that on
// (`markdown.preview.remoteImages`) and the folder is trusted. Written for Hypercode.
package wb_extensions

import "core:os"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import wb "hc:workbench"
import "hc:words"

@(private)
Readme :: struct {
	p:       ^Details_Pane,
	message: ^dom.Element,
	content: ^dom.Element,
	view:    ^base_ui.Markdown_View,
	text:    string, // owned
	folder:  string, // owned: of the installed extension; "" = pictures and links of the package are not here
	waiting: [dynamic]string, // owned sources of pictures that load
	timer:   base.Timer,
}

@(private = "file")
allowed_html: words.Editor_Html

@(private)
readme_shutdown :: proc() {
	if allowed_html.markup.elements != nil do words.editor_html_destroy(&allowed_html, heap())
	allowed_html = {}
}

@(private)
readme_create :: proc(p: ^Details_Pane, box: ^dom.Element) -> ^Readme {
	r := wb.sh_new(Readme)
	r.p = p
	r.waiting.allocator = heap()
	r.message = wb.sh_append(box, "extension-empty")
	r.content = wb.sh_append(box, "markdown-preview") // the styles of the Markdown preview
	options := base_ui.Markdown_View_Options{link_handler = {r, on_link}}
	if m := p.w.ui.markdown; m != nil do options.highlight_data, options.highlight = m.highlight_data, m.highlight
	r.view = base_ui.markdown_view_create(p.w.doc, options)
	dom.append_child(r.content, r.view.element)
	return r
}

@(private)
readme_destroy :: proc(r: ^Readme) {
	readme_clear(r)
	delete(r.waiting)
	base_ui.markdown_view_destroy(r.view)
	free(r, heap())
}

@(private)
readme_clear :: proc(r: ^Readme) {
	wb.sh_clear_timer(&r.timer)
	base_ui.markdown_view_clear(r.view)
	base_ui.markdown_view_invalidate(r.view)
	wb.sh_assign(&r.text, "")
	wb.sh_assign(&r.folder, "")
	for s in r.waiting do delete(s, heap())
	clear(&r.waiting)
}

@(private)
readme_set :: proc(r: ^Readme, text, folder: string) {
	readme_clear(r)
	wb.sh_assign(&r.text, text)
	wb.sh_assign(&r.folder, folder)
	render(r)
}

// What stands there when there is no text.
@(private)
readme_message :: proc(r: ^Readme, text: string) {
	dom.set_text_utf8(r.message, text if r.text == "" else "")
	wb.sh_show(r.message, r.text == "" && text != "")
}

@(private)
readme_theme :: proc(r: ^Readme) {
	if r.view.tree != nil do base_ui.markdown_view_refresh_code(r.view)
}

@(private)
readme_picture :: proc(r: ^Readme, source: string) {
	for s, i in r.waiting do if s == source {
		delete(s, heap())
		unordered_remove(&r.waiting, i)
		if r.timer == 0 do r.timer = base.set_timeout(60, r, proc(data: rawptr) {
			r := (^Readme)(data)
			r.timer = 0
			base_ui.markdown_view_invalidate(r.view)
			render(r)
		})
		return
	}
}

@(private = "file")
render :: proc(r: ^Readme) {
	if r.text == "" do return
	schemes := [?]string{"http", "https", "mailto"}
	pictures := [?]string{"file"}
	options := words.Tree_Options {
		alerts = true, image_sizes = true, link_schemes = schemes[:], image_schemes = pictures[:], url_hook = {r, check_url},
	}
	options.frontmatter = true
	if allowed_html.markup.elements == nil do allowed_html = words.editor_html_create(heap())
	options.allowed = &allowed_html.markup
	if !base_ui.markdown_view_set_text(r.view, r.text, &options) {
		base_ui.markdown_view_clear(r.view)
		wb.sh_assign(&r.text, "")
		readme_message(r, "The README is too large to show.")
	}
}

@(private = "file")
check_url :: proc(data: rawptr, url: string, kind: words.Url_Kind, allocator := context.allocator) -> (result: string, ok: bool) {
	r := (^Readme)(data)
	if kind == .Href do return url, true
	source := ""
	switch {
	case strings.has_prefix(url, "https://"):
		if !wb.sh_bool(r.p.w, "markdown.preview.remoteImages") || !wb.workspace_is_trusted(r.p.w) do return "", false
		source = url
	case:
		source = file_of(r, url) or_return
	}
	path, state := picture_get(source, README_SIZE)
	switch state {
	case .Ready: return strings.concatenate({"file://", path}, allocator), true
	case .Failed:
	case .Loading:
		for s in r.waiting do if s == source do return "", false
		append(&r.waiting, strings.clone(source, heap()))
	}
	return "", false
}

// A file of the package by a relative address: really below its folder, links followed.
@(private = "file")
file_of :: proc(r: ^Readme, url: string) -> (path: string, ok: bool) {
	if r.folder == "" || strings.contains_rune(url, ':') || strings.has_prefix(url, "//") do return
	uri := base.uri_parse(url, allocator = context.temp_allocator) or_return // decodes the path
	full := joined(r.folder, "/", strings.trim_left(uri.path, "/"))
	real, err := os.get_absolute_path(full, context.temp_allocator)
	if err != nil do return
	info, stat_err := os.lstat(real, context.temp_allocator)
	if stat_err != nil || info.type != .Regular do return
	real = real_path(real) or_return
	root := real_path(r.folder) or_return
	return real, strings.has_prefix(real, joined(root, "/"))
}

@(private = "file")
real_path :: proc(path: string) -> (real: string, ok: bool) {
	buffer := make([]u8, 1024, context.temp_allocator) // PATH_MAX of macOS
	if realpath(strings.clone_to_cstring(path, context.temp_allocator), raw_data(buffer)) == nil do return
	return string(cstring(raw_data(buffer))), true
}

foreign import libc "system:System"

@(private = "file", default_calling_convention = "c")
foreign libc {
	realpath :: proc(path: cstring, resolved: [^]u8) -> cstring ---
}

@(private = "file")
on_link :: proc(data: rawptr, link: string, _: ^dom.Event) {
	r := (^Readme)(data)
	lower := strings.to_lower(link, context.temp_allocator)
	switch {
	case strings.has_prefix(lower, "https://"), strings.has_prefix(lower, "http://"), strings.has_prefix(lower, "mailto:"): confirm_external(r.p.w, link)
	case strings.has_prefix(link, "#"): // headings: the page is short
	case:
		// A file of the package opens as text
		path := file_of(r, link[:strings.index_byte(link, '#')] if strings.contains_rune(link, '#') else link) or_break
		open_file(r.p.w, path)
	}
}
