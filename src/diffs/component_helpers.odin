// Written for Hypercode. Small DOM helpers shared by the components, managers and search files of this package.
package diffs

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dom"

// "12.5px" in the temporary allocator.
@(private)
px_text :: proc(value: f64) -> string {
	return strings.concatenate({base.js_number_to_string(value, context.temp_allocator), "px"}, context.temp_allocator)
}

@(private)
clone_text16 :: proc(text: string16, allocator := context.allocator) -> string16 {
	return string16(slice.clone(transmute([]u16)text, allocator))
}

@(private)
int_text :: proc(value: int) -> string {
	return fmt.tprintf("%d", value)
}

// A parsed integer attribute, or `missing`.
@(private)
int_attribute :: proc(el: ^dom.Element, name: string, missing := -1) -> int {
	text, found := dom.get_attribute(el, name)
	if !found do return missing
	value, ok := strconv.parse_int(text, 10)
	return ok ? value : missing
}

@(private)
create_div :: proc(doc: ^dom.Document, attribute := "", value := "") -> ^dom.Element {
	el := dom.create_element(doc, "div")
	if attribute != "" do dom.set_attribute(el, attribute, value)
	return el
}

@(private)
is_tag :: proc(el: ^dom.Element, tag: string) -> bool {
	return el != nil && dom.atom_string(el.tag) == tag
}
