// Ported from vscode/src/vs/editor/browser/viewParts/blockDecorations/blockDecorations.ts (MIT)
package editor_browser

import "core:strings"
import "hc:dom"
import ec "hc:editor_common"

// Decorations with a `block_class_name`: one box around all their lines. End it with view_part_destroy.
Block_Decorations :: struct {
	using part:    View_Part,
	dom_node:      ^dom.Element,
	blocks:        [dynamic]^dom.Element, // owned
	content_width: f64,
	content_left:  f64,
}

block_decorations_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^Block_Decorations {
	b := new(Block_Decorations)
	view_part_init(&b.part, b, ctx)
	b.blocks.allocator = context.allocator
	b.content_width = -1
	b.dom_node = vp_div(vp_document(doc), "blockDecorations-container")
	vp_set_presentation(b.dom_node)
	update(b)

	b.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {return update(cast(^Block_Decorations)data)}
	b.on_scroll_changed = proc(_: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return e.scroll_top_changed || e.scroll_left_changed}
	b.on_decorations_changed = vp_render_after_decorations_changed
	b.on_zones_changed = proc(_: rawptr, _: ec.View_Zones_Changed_Event) -> bool {return true}
	b.render = render
	b.destroy = proc(data: rawptr) {
		b := cast(^Block_Decorations)data
		delete(b.blocks)
		vp_destroy_node(&b.dom_node)
		free(b)
	}
	return b
}

@(private = "file")
update :: proc(b: ^Block_Decorations) -> bool {
	layout_info := b.ctx.configuration.options.layout_info
	content_width := f64(layout_info.content_width - layout_info.vertical_scrollbar_width)
	content_left := f64(layout_info.content_left)
	did_change := b.content_width != content_width || b.content_left != content_left
	b.content_width, b.content_left = content_width, content_left
	return did_change
}

@(private = "file")
render :: proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
	b := cast(^Block_Decorations)data
	count := 0
	for d in rendering_context_get_decorations_in_viewport(ctx) {
		if d.options.block_class_name == "" do continue
		if count == len(b.blocks) {
			n := vp_div(b.dom_node.doc)
			append(&b.blocks, n)
			dom.append_child(b.dom_node, n)
		}
		block := b.blocks[count]

		top, bottom: f64
		if d.options.block_is_after_end {
			// range must be empty
			top = rendering_context_get_vertical_offset_after_line_number(ctx, d.range.end_line_number, false)
			bottom = rendering_context_get_vertical_offset_after_line_number(ctx, d.range.end_line_number, true)
		} else {
			top = rendering_context_get_vertical_offset_for_line_number(ctx, d.range.start_line_number, true)
			if ec.range_is_empty(d.range) && !d.options.block_does_not_collapse {
				bottom = rendering_context_get_vertical_offset_for_line_number(ctx, d.range.start_line_number, false)
			} else {
				bottom = rendering_context_get_vertical_offset_after_line_number(ctx, d.range.end_line_number, true)
			}
		}

		padding := d.options.block_padding.? or_else {} // top, right, bottom, left
		dom.set_class_name(block, strings.concatenate({"blockDecorations-block ", d.options.block_class_name}, context.temp_allocator))
		dom.style_set_px(block, .Left, b.content_left - padding[3])
		dom.style_set_px(block, .Width, b.content_width + padding[3] + padding[1])
		dom.style_set_px(block, .Top, top - ctx.scroll_top - padding[0])
		dom.style_set_px(block, .Height, bottom - top + padding[0] + padding[2])
		count += 1
	}
	for len(b.blocks) > count do dom.destroy(pop(&b.blocks))
}
