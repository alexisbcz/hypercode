// Ported from vscode/src/vs/base/browser/ui/countBadge/{countBadge.ts,countBadge.css} (MIT)
package base_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"

COUNT_BADGE_CSS :: `
.monaco-count-badge {
	padding: 3px 5px;
	border-radius: 11px;
	font-size: 11px;
	min-width: 18px;
	min-height: 18px;
	line-height: 11px;
	font-weight: normal;
	text-align: center;
	display: inline-block;
	box-sizing: border-box;
}

.monaco-count-badge.long {
	padding: 2px 3px;
	border-radius: 2px;
	min-height: auto;
	line-height: normal;
}
`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("countBadge", COUNT_BADGE_CSS)}

Count_Badge_Options :: struct {
	count:        int,
	count_format: string, // {0} is the count; "" = "{0}"
	title_format: string, // of the hover; "" = none
}

// CSS colors; "" = not set.
Count_Badge_Styles :: struct {
	badge_background: string,
	badge_foreground: string,
	badge_border:     string,
}

UNTHEMED_COUNT_STYLES :: Count_Badge_Styles {
	badge_background = "#4D4D4D",
	badge_foreground = "#FFFFFF",
}

// On the heap.
Count_Badge :: struct {
	element:      ^dom.Element, // retained
	count:        int,
	count_format: string, // owned
	title_format: string, // owned
	hover:        base.Disposable,
}

count_badge_create :: proc(container: ^dom.Element, options: Count_Badge_Options, styles: Count_Badge_Styles) -> ^Count_Badge {
	b := new(Count_Badge, ui_heap())
	b.element = dom.node_retain(append_emmet(container, ".monaco-count-badge"))
	b.count = options.count
	b.count_format = strings.clone(options.count_format if options.count_format != "" else "{0}", ui_heap())
	b.title_format = strings.clone(options.title_format, ui_heap())
	dom.style_set(b.element, .Background_Color, styles.badge_background)
	dom.style_set(b.element, .Color, styles.badge_foreground)
	if styles.badge_border != "" do dom.style_set(b.element, .Border, fmt.tprintf("1px solid %s", styles.badge_border))
	render(b)
	update_hover(b)
	return b
}

count_badge_destroy :: proc(b: ^Count_Badge) {
	base.dispose(&b.hover)
	delete(b.count_format, ui_heap())
	delete(b.title_format, ui_heap())
	ui_release_node(cast(^^dom.Node)&b.element)
	free(b, ui_heap())
}

count_badge_set_count :: proc(b: ^Count_Badge, count: int) {
	b.count = count
	render(b)
}

count_badge_set_count_format :: proc(b: ^Count_Badge, count_format: string) {
	old := b.count_format
	b.count_format = strings.clone(count_format, ui_heap())
	delete(old, ui_heap())
	render(b)
}

count_badge_set_title_format :: proc(b: ^Count_Badge, title_format: string) {
	old := b.title_format
	b.title_format = strings.clone(title_format, ui_heap())
	delete(old, ui_heap())
	update_hover(b)
}

@(private = "file")
format_count :: proc(format: string, count: int) -> string {
	text, _ := strings.replace_all(format, "{0}", fmt.tprint(count), context.temp_allocator)
	return text
}

@(private = "file")
render :: proc(b: ^Count_Badge) {dom.set_text_utf8(b.element, format_count(b.count_format, b.count))}

@(private = "file")
update_hover :: proc(b: ^Count_Badge) {
	if b.title_format == "" {
		base.dispose(&b.hover)
		return
	}
	service := get_base_layer_hover_delegate()
	if b.hover.dispose != nil || service.setup_delayed_hover_at_mouse == nil do return
	b.hover = service.setup_delayed_hover_at_mouse(service.data, b.element, {data = b, create = proc(data: rawptr) -> Hover_Options {
		self := cast(^Count_Badge)data
		return {content = format_count(self.title_format, self.count), appearance = {compact = true}}
	}}, {})
}
