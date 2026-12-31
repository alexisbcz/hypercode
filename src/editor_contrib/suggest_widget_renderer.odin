// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestWidgetRenderer.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:icons"
import "hc:platform"
import "hc:regex"

@(private = "file")
more_info_icon: base.Theme_Icon

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// Called by register_suggest.
@(private)
suggest_renderer_register_icon :: proc() {
	more_info_icon = platform.register_icon("suggest-more-info", base.CODICON_CHEVRON_RIGHT, "Icon for more information in the suggest widget.")
}

// ---------------------------------------------------------------------------------------------------------------------
// The color of a suggestion

@(private = "file")
COLOR :: `(#([\da-fA-F]{3}){1,2}|(rgb|hsl)a\(\s*(\d{1,3}%?\s*,\s*){3}(1|0?\.\d+)\)|(rgb|hsl)\(\s*\d{1,3}%?(\s*,\s*\d{1,3}%?){2}\s*\))`

@(private = "file")
matcher: regex.Matcher

@(private = "file")
find_color :: proc(text: string16, strict: bool) -> (start, end: int, ok: bool) {
	@(static) programs: [2]^regex.Program
	program := &programs[1 if strict else 0]
	if program^ == nil {
		context.allocator = heap()
		compiled, err := regex.compile(string16("^" + COLOR + "$") if strict else string16(COLOR), {.Ignore_Case} if strict else {}, heap())
		if err.kind != .None do return
		program^ = compiled
	}
	if matcher.allocator.procedure == nil do regex.matcher_init(&matcher, heap())
	r := regex.Regex{program = program^, matcher = &matcher}
	match, status := regex.regex_exec(&r, regex.input(text))
	if status != .Match do return
	return match.captures[0].start, match.captures[0].end, true
}

// In the temp allocator.
@(private = "file")
extract_color :: proc(item: ^Suggest_Item) -> (color: string, ok: bool) {
	temp := context.temp_allocator
	if _, _, found := find_color(item.text_label, true); found do return base.utf16_to_string(item.text_label, temp), true
	if item.completion.detail != "" {
		if _, _, found := find_color(base.string_to_utf16(item.completion.detail, temp), true); found do return item.completion.detail, true
	}
	text: string
	switch d in item.completion.documentation {
	case string: text = d
	case base.Markdown_String: text = d.value
	case: return
	}
	value := base.string_to_utf16(text, temp)
	start, end := find_color(value, false) or_return
	if start != 0 && end != len(value) do return
	return base.utf16_to_string(value[start:end], temp), true
}

// ---------------------------------------------------------------------------------------------------------------------
// Rows

// Flexbox
// < ------------- left ------------ >     < --- right -- >
// <icon><label><signature><qualifier>     <type><readmore>
@(private = "file")
Template :: struct {
	renderer:         ^Suggest_Item_Renderer,
	root:             ^dom.Element,
	main:             ^dom.Element,
	left, right:      ^dom.Element,
	icon:             ^dom.Element,
	colorspan:        ^dom.Element,
	icon_label:       ^ui.Icon_Label,
	icon_container:   ^dom.Element,
	parameters_label: ^dom.Element,
	qualifier_label:  ^dom.Element,
	details_label:    ^dom.Element, // `detail` of the item or `description` of its label
	read_more:        ^dom.Element,
}

Suggest_Item_Renderer :: struct {
	editor:                ^eb.Code_Editor,
	on_did_toggle_details: base.Emitter(struct{}),
}

suggest_item_renderer_create :: proc(editor: ^eb.Code_Editor) -> ^Suggest_Item_Renderer {
	r := new(Suggest_Item_Renderer, heap())
	r.editor = editor
	return r
}

suggest_item_renderer_destroy :: proc(r: ^Suggest_Item_Renderer) {
	base.emitter_destroy(&r.on_did_toggle_details)
	free(r, heap())
}

// For the list. The elements are ^Suggest_Item.
suggest_item_renderer_list_renderer :: proc(r: ^Suggest_Item_Renderer) -> ui.List_Renderer {
	return {data = r, template_id = "suggestion", render_template = render_template, render_element = render_element, dispose_template = proc(_: rawptr, template_data: rawptr) {
		t := cast(^Template)template_data
		ui.icon_label_destroy(t.icon_label)
		free(t, heap())
	}}
}

@(private = "file")
render_template :: proc(data: rawptr, container: ^dom.Element) -> rawptr {
	t := new(Template, heap())
	t.renderer = cast(^Suggest_Item_Renderer)data
	t.root = container
	dom.add_class(container, "show-file-icons")

	t.icon = ui.append_emmet(container, ".icon")
	t.colorspan = ui.append_emmet(t.icon, "span.colorspan")
	text := ui.append_emmet(container, ".contents")
	t.main = ui.append_emmet(text, ".main")
	t.icon_container = ui.append_emmet(t.main, ".icon-label.codicon")
	t.left = ui.append_emmet(t.main, "span.left")
	t.right = ui.append_emmet(t.main, "span.right")
	t.icon_label = ui.icon_label_create(t.left, {support_highlights = true, support_icons = true})
	t.parameters_label = ui.append_emmet(t.left, "span.signature-label")
	t.qualifier_label = ui.append_emmet(t.left, "span.qualifier-label")
	t.details_label = ui.append_emmet(t.right, "span.details-label")

	t.read_more = ui.append_emmet(t.right, "span.readMore", {"title", "Read More"})
	for class in base.theme_icon_as_class_name_array(more_info_icon, context.temp_allocator) do dom.add_class(t.read_more, class)
	// It is hidden while there is nothing to read
	dom.add_listener(t.read_more, .Mouse_Down, t, proc(_: rawptr, e: ^dom.Event) {
		dom.stop_propagation(e)
		dom.prevent_default(e)
	})
	dom.add_listener(t.read_more, .Click, t, proc(data: rawptr, e: ^dom.Event) {
		dom.stop_propagation(e)
		dom.prevent_default(e)
		base.fire(&(cast(^Template)data).renderer.on_did_toggle_details, struct{}{})
	})
	return t
}

@(private = "file")
configure_font :: proc(t: ^Template) {
	options := eb.code_editor_get_options(t.renderer.editor)
	font_info := &options.font_info
	font_size := f64(options.suggest_font_size) if options.suggest_font_size != 0 else font_info.font_size
	line_height := f64(options.suggest_line_height) if options.suggest_line_height != 0 else f64(font_info.line_height)

	dom.style_set_px(t.root, .Font_Size, font_size)
	dom.style_set(t.root, .Font_Weight, font_info.font_weight)
	dom.style_set_px(t.root, .Letter_Spacing, font_info.letter_spacing)
	dom.style_set(t.main, .Font_Family, ec.bare_font_info_get_massaged_font_family(&font_info.bare, context.temp_allocator))
	dom.style_set(t.main, .Font_Feature_Settings, font_info.font_feature_settings)
	dom.style_set(t.main, .Font_Variation_Settings, font_info.font_variation_settings)
	dom.style_set_px(t.main, .Line_Height, line_height)
	for el in ([2]^dom.Element{t.icon, t.read_more}) {
		dom.style_set_px(el, .Height, line_height)
		dom.style_set_px(el, .Width, line_height)
	}
}

@(private = "file")
render_element :: proc(data: rawptr, element: rawptr, _: int, template_data: rawptr, _: ui.List_Element_Render_Details) {
	r, t, item := cast(^Suggest_Item_Renderer)data, cast(^Template)template_data, cast(^Suggest_Item)element
	temp := context.temp_allocator
	configure_font(t)

	completion := &item.completion
	dom.style_remove(t.colorspan, .Background_Color)

	extra_classes := make([dynamic]string, temp)
	matches := base.create_matches(item.score, temp)
	theme := &r.editor.services.theme.file_icon_theme
	file_icon: ^icons.File_Icon

	color, is_color := "", false
	if completion.kind == .Color do color, is_color = extract_color(item)
	if is_color {
		// special logic for 'color' completion items
		dom.set_class_name(t.icon, "icon customcolor")
		dom.set_class_name(t.icon_container, "icon hide")
		dom.style_set(t.colorspan, .Background_Color, color)
	} else if completion.kind == .File && theme.has_file_icons {
		// special logic for 'file' completion items: the icon of what looks like a file name, the label or the detail
		dom.set_class_name(t.icon, "icon hide")
		dom.set_class_name(t.icon_container, "icon hide")
		append(&extra_classes, "file-icon")
		label := base.utf16_to_string(item.text_label, temp)
		path := label if specificity(label) > specificity(completion.detail) else completion.detail
		models := platform.services_get(r.editor.services, ec.Model_Service)
		if languages := platform.services_get(r.editor.services, ec.Language_Service); languages != nil {
			file_icon = ec.get_file_icon(models, languages, base.uri_from("fake", path = path, allocator = temp))
		} else {
			file_icon = icons.file_icon_for_path(path)
		}
	} else if completion.kind == .Folder && theme.has_folder_icons {
		// special logic for 'folder' completion items
		dom.set_class_name(t.icon, "icon hide")
		dom.set_class_name(t.icon_container, "icon hide")
		append(&extra_classes, "folder-icon")
		file_icon = icons.folder_icon(false)
	} else {
		// normal icon
		dom.set_class_name(t.icon, "icon hide")
		classes := base.theme_icon_as_class_name(ec.completion_item_kind_to_icon(completion.kind), temp)
		dom.set_class_name(t.icon_container, strings.concatenate({"suggest-icon ", classes}, temp))
	}

	if .Deprecated in completion.tags {
		append(&extra_classes, "deprecated")
		matches = nil
	}

	ui.icon_label_set_label(t.icon_label, item.text_label, "", {label_escape_new_lines = true, matches = matches, extra_classes = extra_classes[:]})
	if file_icon != nil && t.icon_label.file_icon_node != nil do draw_file_icon(t.icon_label.file_icon_node, file_icon, r.editor)

	if suggest_is_string_label(completion.label) {
		dom.set_text(t.parameters_label, "")
		detail, _ := strings.remove_all(completion.detail, "\r", temp)
		detail, _ = strings.remove_all(detail, "\n", temp)
		dom.set_text_utf8(t.details_label, detail)
		dom.add_class(t.root, "string-label")
	} else {
		dom.set_text(t.parameters_label, strip_new_lines(completion.label.detail))
		dom.set_text(t.details_label, strip_new_lines(completion.label.description))
		dom.remove_class(t.root, "string-label")
	}

	ui.dom_set_visibility(eb.code_editor_get_options(r.editor).suggest.show_inline_details, t.details_label)
	can_expand := can_expand_completion_item(item)
	dom.toggle_class(t.right, "can-expand-details", can_expand)
	ui.dom_set_visibility(can_expand, t.read_more)
}

// How many CSS classes an icon theme would get for the path.
@(private = "file")
specificity :: proc(path: string) -> int {
	slash := strings.last_index_byte(path, '/')
	name := path[slash + 1:]
	if name == "" do return 0
	return 2 + strings.count(name, ".") + (1 if slash > 0 else 0)
}

@(private = "file")
strip_new_lines :: proc(text: string16) -> string16 {
	out := base.text_buffer(u16, len(text), context.temp_allocator)
	for unit in base.text_units(text) do if unit != '\r' && unit != '\n' do append(&out, unit)
	return string16(out[:])
}

// Upstream gets the icon from the style sheet of the icon theme.
@(private = "file")
draw_file_icon :: proc(node: ^dom.Element, file_icon: ^icons.File_Icon, editor: ^eb.Code_Editor) {
	dom.clear_children(node)
	icon := icons.icon_get(file_icon.icon)
	if icon == nil do return
	shape := icons.icon_flatten(icon, allocator = heap())
	defer icons.icon_shape_destroy(&shape, heap())
	theme_type := platform.theme_service_get_color_theme(editor.services.theme).type
	dark := theme_type == .Dark || theme_type == .High_Contrast_Dark

	svg := dom.append_child(node, dom.create_svg_element(node.doc, "svg"))
	dom.set_attribute(svg, "viewBox", fmt.tprintf("0 0 %v %v", shape.size.x, shape.size.y))
	dom.set_attribute(svg, "width", "16")
	dom.set_attribute(svg, "height", "16")
	for path in shape.paths {
		d := strings.builder_make(context.temp_allocator)
		for first, i in path.contours {
			end := path.contours[i + 1] if i + 1 < len(path.contours) else len(path.points)
			for point, j in path.points[first:end] do fmt.sbprintf(&d, "%s%v %v", "M" if j == 0 else "L", point.x, point.y)
			strings.write_byte(&d, 'Z')
		}
		c := icons.file_icon_path_color(file_icon, path, dark)
		el := dom.append_child(svg, dom.create_svg_element(node.doc, "path"))
		dom.set_attribute(el, "d", strings.to_string(d))
		dom.set_attribute(el, "fill-rule", "evenodd" if path.even_odd else "nonzero")
		dom.set_attribute(el, "fill", fmt.tprintf("rgba(%d, %d, %d, %v)", int(c.r * 255 + .5), int(c.g * 255 + .5), int(c.b * 255 + .5), c.a))
	}
}
