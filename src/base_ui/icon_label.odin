// Ported from vscode/src/vs/base/browser/ui/iconLabel/{iconLabel.ts,iconlabel.css} (MIT)
// Text offsets are UTF-16 units.
package base_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"

ICON_LABEL_CSS :: `
/* ---------- Icon label ---------- */

.monaco-icon-label {
	display: flex; /* required for icons support :before rule */
	overflow: hidden;
	text-overflow: ellipsis;
}

.monaco-icon-label::before {

	/* svg icons rendered as background image */
	background-size: 16px;
	background-position: left center;
	background-repeat: no-repeat;
	padding-right: 6px;
	width: 16px;
	height: 22px;
	line-height: inherit !important;
	display: inline-block;

	/* fonts icons */
	-webkit-font-smoothing: antialiased;
	-moz-osx-font-smoothing: grayscale;
	vertical-align: top;

	flex-shrink: 0; /* fix for https://github.com/microsoft/vscode/issues/13787 */
}

.monaco-icon-label.colored-icon::before,
.monaco-icon-label.colored-icon > .monaco-icon-label-iconpath {
	color: var(--monaco-icon-label-icon-color);
}

.monaco-icon-label-iconpath {
	width: 16px;
	height: 22px;
	margin-right: 6px;
	display: flex;
}

.monaco-file-icon {
	display: var(--file-icon-display, none);
	position: relative;
	width: 16px;
	height: 16px;
	flex-shrink: 0;
	pointer-events: none;
	background-size: 16px;
	background-position: left center;
	background-repeat: no-repeat;
}

.monaco-icon-label > .monaco-file-icon {
	height: 22px;
}

/* A theme icon in its own element, such as a spinning one, centered so that it turns in place. */
.monaco-icon-label > .monaco-icon-label-iconpath.codicon {
	display: flex;
	align-items: center;
	justify-content: center;
}

/* A spinning icon stands still while motion is reduced. */
.monaco-reduce-motion .monaco-icon-label > .monaco-icon-label-iconpath.codicon-modifier-spin {
	animation: none;
}

/* The in-progress icon spins as the pixel spinner in place of its glyph, which shows standing still while motion is reduced. */
.monaco-icon-label > .monaco-icon-label-iconpath.codicon-session-in-progress.codicon-modifier-spin::before,
.monaco-reduce-motion .monaco-icon-label > .monaco-icon-label-iconpath > .monaco-pixel-spinner {
	display: none;
}

.monaco-reduce-motion .monaco-icon-label > .monaco-icon-label-iconpath.codicon-session-in-progress.codicon-modifier-spin::before {
	display: inline;
}

.monaco-icon-label-container.disabled {
	color: var(--vscode-disabledForeground);
}
.monaco-icon-label > .monaco-icon-label-container {
	min-width: 0;
	overflow: hidden;
	text-overflow: ellipsis;
	flex: 1;
}

.monaco-icon-label > .monaco-icon-label-container > .monaco-icon-name-container > .label-name {
	color: inherit;
	white-space: pre; /* enable to show labels that include multiple whitespaces */
}

.monaco-icon-label > .monaco-icon-label-container > .monaco-icon-name-container > .label-name > .label-separator {
	margin: 0 2px;
	opacity: 0.5;
}

.monaco-icon-label > .monaco-icon-label-container > .monaco-icon-suffix-container > .label-suffix {
	opacity: .7;
	white-space: pre;
}

.monaco-icon-label > .monaco-icon-label-container > .monaco-icon-description-container > .label-description {
	opacity: .7;
	margin-left: 0.5em;
	font-size: 0.9em;
	white-space: pre; /* enable to show labels that include multiple whitespaces */
}

.monaco-icon-label.nowrap > .monaco-icon-label-container > .monaco-icon-description-container > .label-description{
	white-space: nowrap
}

.vs .monaco-icon-label > .monaco-icon-label-container > .monaco-icon-description-container > .label-description {
	opacity: .95;
}

.monaco-icon-label.bold > .monaco-icon-label-container > .monaco-icon-name-container > .label-name,
.monaco-icon-label.bold > .monaco-icon-label-container > .monaco-icon-suffix-container > .label-suffix,
.monaco-icon-label.bold > .monaco-icon-label-container > .monaco-icon-description-container > .label-description {
	font-weight: bold;
}

.monaco-icon-label.italic > .monaco-icon-label-container > .monaco-icon-name-container > .label-name,
.monaco-icon-label.italic > .monaco-icon-label-container > .monaco-icon-suffix-container > .label-suffix,
.monaco-icon-label.italic > .monaco-icon-label-container > .monaco-icon-description-container > .label-description {
	font-style: italic;
}

.monaco-icon-label.deprecated {
	text-decoration: line-through;
	opacity: 0.66;
}

.monaco-icon-label.strikethrough > .monaco-icon-label-container > .monaco-icon-name-container > .label-name,
.monaco-icon-label.strikethrough > .monaco-icon-label-container > .monaco-icon-suffix-container > .label-suffix,
.monaco-icon-label.strikethrough > .monaco-icon-label-container > .monaco-icon-description-container > .label-description {
	text-decoration: line-through;
}

.monaco-icon-label::after,
.monaco-icon-label > .monaco-decoration-badge-content {
	opacity: 0.75;
	font-size: 90%;
	font-weight: 600;
	margin: auto 16px 0 5px; /* https://github.com/microsoft/vscode/issues/113223 */
	text-align: center;
}

.monaco-icon-label > .monaco-decoration-badge-content {
	display: flex;
	align-items: center;
	flex-shrink: 0;
	white-space: pre;
}

.monaco-decoration-badge-content > .monaco-decoration-badge-last-character {
	flex-shrink: 0;
	width: 16px;
}

.monaco-list:focus .selected .monaco-icon-label > .monaco-decoration-badge-content {
	color: inherit;
}

/* make sure selection color wins when a label is being selected */
.monaco-list:focus .selected .monaco-icon-label, /* list */
.monaco-list:focus .selected .monaco-icon-label::after
{
	color: inherit !important;
}

.monaco-list-row.focused .monaco-icon-label > .monaco-icon-label-container > .monaco-icon-description-container > .label-description,
.monaco-list-row.selected .monaco-icon-label > .monaco-icon-label-container > .monaco-icon-description-container > .label-description {
	opacity: 1;
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("iconLabel", ICON_LABEL_CSS)}

Icon_Label_Creation_Options :: struct {
	support_highlights:             bool,
	support_description_highlights: bool,
	support_icons:                  bool,
	hover_delegate:                 ^Hover_Delegate, // borrowed; nil = the default one
	hover_target_override:          ^dom.Element, // an ancestor of the label that shows its hover
}

Icon_Path :: union {
	base.Uri,
	base.Theme_Icon,
}

Icon_Label_Value_Options :: struct {
	title:                Managed_Hover_Content,
	description_title:    Managed_Hover_Content,
	suffix:               string16,
	extra_classes:        []string,
	bold:                 bool,
	italic:               bool,
	strikethrough:        bool,
	matches:              []base.Match,
	label_escape_new_lines: bool,
	description_matches:  []base.Match,
	disabled_command:     bool,
	separator:            string16, // between the parts of a label; "" = "/"
	dom_id:               string,
	icon_path:            Icon_Path,
	icon_color:           string, // CSS color of its icon, such as of a theme icon with a color of its own
	support_icons:        Maybe(bool), // default: as created
}

@(private = "file")
Hover_Slot :: enum u8 {
	Element,
	Label_Container,
	Description,
}

// An icon, a name, a suffix and a description. On the heap.
Icon_Label :: struct {
	element:               ^dom.Element, // retained
	options:               Icon_Label_Creation_Options,
	classes:               string, // of `element`, as last set; lives forever in `dom`
	label_container:       ^dom.Element,
	name_container:        ^dom.Element,
	single_label:          ^dom.Element, // <a>, nil while there are several
	name_labels:           [dynamic]^Highlighted_Label, // with highlights or icons
	labels_key:            [dynamic]u16, // everything that several labels were rendered from
	has_labels:            bool,
	description_container: ^dom.Element,
	description_node:      ^dom.Element, // nil until there is a description
	description_label:     ^Highlighted_Label, // with support_description_highlights
	suffix_node:           ^dom.Element,
	icon_node:             ^dom.Element,
	file_icon_node:        ^dom.Element,
	// The pixel spinner its icon shows for PIXEL_SPINNER_ICON, kept as the label updates so that it keeps running.
	icon_spinner:          Pixel_Spinner,
	hovers:                [Hover_Slot]Managed_Hover,
}

icon_label_create :: proc(container: ^dom.Element, options := Icon_Label_Creation_Options{}) -> ^Icon_Label {
	l := new(Icon_Label, ui_heap())
	l.name_labels.allocator, l.labels_key.allocator = ui_heap(), ui_heap()
	l.options = options
	l.element = dom.node_retain(append_emmet(container, ".monaco-icon-label"))
	l.classes = dom.class_name(l.element)
	l.label_container = append_emmet(l.element, ".monaco-icon-label-container")
	l.name_container = append_emmet(l.label_container, "span.monaco-icon-name-container")
	return l
}

icon_label_destroy :: proc(l: ^Icon_Label) {
	for &h in l.hovers do managed_hover_dispose(&h)
	pixel_spinner_destroy(&l.icon_spinner)
	destroy_name_labels(l)
	delete(l.name_labels)
	delete(l.labels_key)
	if l.description_label != nil do highlighted_label_destroy(l.description_label)
	ui_release_node(cast(^^dom.Node)&l.element)
	free(l, ui_heap())
}

icon_label_set_single_label :: proc(l: ^Icon_Label, label: string16, description: string16 = "", options := Icon_Label_Value_Options{}) {
	parts := [1]string16{label}
	set_label(l, parts[:], false, description, options)
}
icon_label_set_labels :: proc(l: ^Icon_Label, labels: []string16, description: string16 = "", options := Icon_Label_Value_Options{}) {
	set_label(l, labels, true, description, options)
}
// One name, or several with separators between them. Everything is borrowed for the call.
icon_label_set_label :: proc {
	icon_label_set_single_label,
	icon_label_set_labels,
}

@(private = "file")
set_label :: proc(l: ^Icon_Label, labels: []string16, multiple: bool, description: string16, options: Icon_Label_Value_Options) {
	classes := strings.builder_make(context.temp_allocator)
	strings.write_string(&classes, "monaco-icon-label")
	add :: proc(b: ^strings.Builder, class: string) {
		strings.write_byte(b, ' ')
		strings.write_string(b, class)
	}
	is_file := false
	for class in options.extra_classes {
		add(&classes, class)
		if class == "file-icon" || class == "folder-icon" || class == "rootfolder-icon" do is_file = true
	}
	if options.bold do add(&classes, "bold")
	if options.italic do add(&classes, "italic")
	if options.strikethrough do add(&classes, "strikethrough")
	if options.icon_color != "" do add(&classes, "colored-icon")

	update_icon(l, options)
	has_file_icon := options.icon_path == nil && is_file
	if has_file_icon && l.file_icon_node == nil {
		l.file_icon_node = emmet(l.element.doc, "span.monaco-icon-label-iconpath.monaco-file-icon", {"aria-hidden", "true"})
		dom.prepend_child(l.element, l.file_icon_node)
	} else if !has_file_icon && l.file_icon_node != nil {
		dom.destroy(l.file_icon_node)
		l.file_icon_node = nil
	}

	// Only when it changed, so that classes which others added stay
	if l.classes != strings.to_string(classes) {
		dom.set_class_name(l.element, strings.to_string(classes))
		l.classes = dom.class_name(l.element)
	}
	if options.icon_color != "" do dom.style_set_property(l.element, "--monaco-icon-label-icon-color", options.icon_color)
	else do dom.style_remove_property(l.element, "--monaco-icon-label-icon-color")

	title, has_text_title := options.title.(string)
	aria_label := title
	if options.title != nil && !has_text_title {
		b := strings.builder_make(context.temp_allocator)
		for label, i in labels {
			if i > 0 do strings.write_byte(&b, ',')
			strings.write_string(&b, base.utf16_to_string(label, context.temp_allocator))
		}
		aria_label = strings.to_string(b)
	}
	dom.set_attribute(l.element, "aria-label", aria_label)
	dom.set_class_name(l.label_container, "monaco-icon-label-container disabled" if options.disabled_command else "monaco-icon-label-container")

	// The title moves to the other element when a description title comes or goes
	if is_empty(options.description_title) {
		setup_hover(l, .Label_Container, l.label_container, nil)
		setup_hover(l, .Element, l.element, options.title)
	} else {
		setup_hover(l, .Element, l.element, nil)
		setup_hover(l, .Label_Container, l.label_container, options.title)
	}

	support_icons := options.support_icons.? or_else l.options.support_icons
	if l.options.support_highlights || l.options.support_icons do set_name_with_highlights(l, labels, multiple, options, support_icons)
	else do set_name(l, labels, multiple, options)

	if description != "" || l.description_node != nil {
		if l.description_node == nil {
			l.description_container = append_emmet(l.label_container, "span.monaco-icon-description-container")
			l.description_node = append_emmet(l.description_container, "span.label-description")
			if l.options.support_description_highlights do l.description_label = highlighted_label_create(l.description_node)
		}
		if l.description_label != nil {
			highlighted_label_set(
				l.description_label, description, to_highlights(options.description_matches), "", options.label_escape_new_lines, support_icons,
			)
			setup_hover(l, .Description, l.description_label.element, options.description_title)
		} else {
			text := description
			if options.label_escape_new_lines do text = highlighted_label_escape_new_lines(text, nil, context.temp_allocator)
			dom.set_text(l.description_node, text)
			setup_hover(l, .Description, l.description_node, options.description_title)
			if description == "" do dom.style_set_px(l.description_node, .Margin_Left, 0)
			else do dom.style_remove(l.description_node, .Margin_Left)
		}
	}
	if options.suffix != "" || l.suffix_node != nil {
		if l.suffix_node == nil {
			container := emmet(l.element.doc, "span.monaco-icon-suffix-container")
			dom.insert_after(l.name_container, container)
			l.suffix_node = append_emmet(container, "span.label-suffix")
		}
		dom.set_text(l.suffix_node, options.suffix)
	}
}

@(private = "file")
is_empty :: proc(content: Managed_Hover_Content) -> bool {
	text, is_text := content.(string)
	return content == nil || is_text && text == ""
}

@(private = "file")
update_icon :: proc(l: ^Icon_Label, options: Icon_Label_Value_Options) {
	icon, is_theme_icon := options.icon_path.(base.Theme_Icon)
	shows_pixel_spinner := is_theme_icon && icon.id == PIXEL_SPINNER_ICON.id
	if !shows_pixel_spinner && l.icon_spinner.element != nil {
		element := l.icon_spinner.element
		pixel_spinner_destroy(&l.icon_spinner)
		dom.destroy(element)
	}
	if options.icon_path == nil {
		if l.icon_node != nil do dom.destroy(l.icon_node)
		l.icon_node = nil
		return
	}
	if l.icon_node == nil {
		l.icon_node = emmet(l.element.doc, ".monaco-icon-label-iconpath")
		dom.prepend_child(l.element, l.icon_node)
		dom.style_set(l.icon_node, .Background_Repeat, "no-repeat")
		dom.style_set(l.icon_node, .Background_Position, "center")
		dom.style_set(l.icon_node, .Background_Size, "contain")
	}
	switch path in options.icon_path {
	case base.Theme_Icon:
		class := base.theme_icon_as_class_name(path, context.temp_allocator)
		dom.set_class_name(l.icon_node, strings.concatenate({"monaco-icon-label-iconpath ", class}, context.temp_allocator))
		dom.style_remove(l.icon_node, .Background_Image)
	case base.Uri:
		dom.set_class_name(l.icon_node, "monaco-icon-label-iconpath")
		dom.style_set(l.icon_node, .Background_Image, as_css_url(path, context.temp_allocator))
	}
	if shows_pixel_spinner && l.icon_spinner.element == nil do l.icon_spinner = pixel_spinner_create(l.icon_node)
}

@(private = "file")
setup_hover :: proc(l: ^Icon_Label, slot: Hover_Slot, element: ^dom.Element, tooltip: Managed_Hover_Content) {
	managed_hover_dispose(&l.hovers[slot])
	if is_empty(tooltip) {
		dom.remove_attribute(element, "title")
		return
	}
	target := element
	if l.options.hover_target_override != nil {
		assert(is_ancestor(element, l.options.hover_target_override), "hover_target_override must be an ancestor of the element")
		target = l.options.hover_target_override
	}
	delegate := l.options.hover_delegate if l.options.hover_delegate != nil else get_default_hover_delegate(.Mouse)
	l.hovers[slot] = w_setup_managed_hover(delegate, target, tooltip)
}

@(private = "file")
to_highlights :: proc(matches: []base.Match) -> []Highlight {
	r := make([]Highlight, len(matches), context.temp_allocator)
	for m, i in matches do r[i] = {start = m.start, end = m.end}
	return r
}

@(private = "file")
destroy_name_labels :: proc(l: ^Icon_Label) {
	for label in l.name_labels do highlighted_label_destroy(label)
	clear(&l.name_labels)
}

@(private = "file")
clear_name :: proc(l: ^Icon_Label, multiple: bool) {
	destroy_name_labels(l)
	dom.clear_children(l.name_container)
	l.single_label = nil
	l.has_labels = multiple
	dom.toggle_class(l.name_container, "multiple", multiple)
}

@(private = "file")
append_name :: proc(l: ^Icon_Label, options: Icon_Label_Value_Options, index: int, count := 0) -> ^dom.Element {
	name := append_emmet(l.name_container, "a.label-name")
	if count == 0 {
		if options.dom_id != "" do dom.set_id(name, options.dom_id)
		return name
	}
	if options.dom_id != "" do dom.set_id(name, fmt.tprintf("%s_%d", options.dom_id, index))
	dom.set_attribute(name, "data-icon-label-count", fmt.tprint(count))
	dom.set_attribute(name, "data-icon-label-index", fmt.tprint(index))
	dom.set_attribute(name, "role", "treeitem")
	return name
}

// Whether several labels must be rendered again.
@(private = "file")
labels_changed :: proc(l: ^Icon_Label, labels: []string16, options: Icon_Label_Value_Options, separator: string16, support_icons: bool) -> bool {
	key := make([dynamic]u16, context.temp_allocator)
	put_number :: proc(key: ^[dynamic]u16, n: int) {append(key, u16(n), u16(n >> 16))}
	put_text :: proc(key: ^[dynamic]u16, text: string16) {
		put_number(key, len(text))
		append(key, ..base.text_units(text))
	}
	put_number(&key, len(labels))
	for label in labels do put_text(&key, label)
	put_text(&key, separator)
	put_text(&key, base.string_to_utf16(options.dom_id, context.temp_allocator))
	put_number(&key, int(options.label_escape_new_lines) | int(support_icons) << 1)
	for m in options.matches {
		put_number(&key, m.start)
		put_number(&key, m.end)
	}
	if l.has_labels && string16(l.labels_key[:]) == string16(key[:]) do return false
	clear(&l.labels_key)
	append(&l.labels_key, ..key[:])
	return true
}

@(private = "file")
set_name :: proc(l: ^Icon_Label, labels: []string16, multiple: bool, options: Icon_Label_Value_Options) {
	if !multiple {
		if l.single_label == nil {
			clear_name(l, false)
			l.single_label = append_name(l, options, 0)
		}
		dom.set_text(l.single_label, labels[0])
		return
	}
	separator := options.separator if options.separator != "" else "/"
	if !labels_changed(l, labels, options, separator, false) do return
	clear_name(l, true)
	for label, i in labels {
		dom.set_text(append_name(l, options, i, len(labels)), label)
		if i < len(labels) - 1 do dom.set_text(append_emmet(l.name_container, "span.label-separator"), separator)
	}
}

@(private = "file")
set_name_with_highlights :: proc(l: ^Icon_Label, labels: []string16, multiple: bool, options: Icon_Label_Value_Options, support_icons: bool) {
	if !multiple {
		if l.single_label == nil {
			clear_name(l, false)
			l.single_label = append_name(l, options, 0)
			append(&l.name_labels, highlighted_label_create(l.single_label))
		}
		highlighted_label_set(l.name_labels[0], labels[0], to_highlights(options.matches), "", options.label_escape_new_lines, support_icons)
		return
	}
	separator := options.separator if options.separator != "" else "/"
	if !labels_changed(l, labels, options, separator, support_icons) do return
	clear_name(l, true)
	start := 0 // of the label in the joined text, which the matches refer to
	for label, i in labels {
		end := start + len(label)
		highlights := make([dynamic]Highlight, context.temp_allocator)
		for m in options.matches {
			from, to := max(m.start, start), min(m.end, end)
			if from < to do append(&highlights, Highlight{start = from - start, end = to - start})
		}
		start = end + len(separator)
		name := append_name(l, options, i, len(labels))
		highlighted := highlighted_label_create(name)
		append(&l.name_labels, highlighted)
		highlighted_label_set(highlighted, label, highlights[:], "", options.label_escape_new_lines, support_icons)
		if i < len(labels) - 1 do dom.set_text(append_emmet(name, "span.label-separator"), separator)
	}
}
