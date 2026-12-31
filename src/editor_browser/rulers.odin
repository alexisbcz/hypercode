// Ported from vscode/src/vs/editor/browser/viewParts/rulers/rulers.ts (MIT)
package editor_browser

import "core:fmt"
import "hc:dom"
import ec "hc:editor_common"

// Vertical lines at certain columns of the editor. End it with view_part_destroy.
Rulers :: struct {
	using part:      View_Part,
	dom_node:        ^dom.Element,
	rendered_rulers: [dynamic]^dom.Element,
}

rulers_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^Rulers {
	r := new(Rulers)
	view_part_init(&r.part, r, ctx)
	r.rendered_rulers.allocator = context.allocator
	r.dom_node = vp_div(vp_document(doc), "view-rulers")
	vp_set_presentation(r.dom_node)
	r.on_configuration_changed = proc(_: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {return true}
	r.on_scroll_changed = proc(_: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return e.scroll_height_changed}
	r.render = proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
		r := cast(^Rulers)data
		options := r.ctx.configuration.options
		for len(r.rendered_rulers) < len(options.rulers) {
			node := vp_div(r.dom_node.doc, "view-ruler")
			dom.style_set(node, .Width, "1ch")
			dom.append_child(r.dom_node, node)
			append(&r.rendered_rulers, node)
		}
		for len(r.rendered_rulers) > len(options.rulers) do dom.destroy(pop(&r.rendered_rulers))

		for ruler, i in options.rulers {
			node := r.rendered_rulers[i]
			if color := ruler.color.? or_else ""; color != "" do dom.style_set(node, .Box_Shadow, fmt.tprintf("1px 0 0 0 %s inset", color))
			else do dom.style_remove(node, .Box_Shadow)
			dom.style_set_px(node, .Height, min(ctx.scroll_height, 1000000))
			dom.style_set_px(node, .Left, f64(ruler.column) * options.font_info.typical_halfwidth_character_width)
		}
	}
	r.destroy = proc(data: rawptr) {
		r := cast(^Rulers)data
		delete(r.rendered_rulers)
		vp_destroy_node(&r.dom_node)
		free(r)
	}
	return r
}
