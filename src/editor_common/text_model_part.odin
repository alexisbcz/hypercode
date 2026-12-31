// Ported from vscode/src/vs/editor/common/model/textModelPart.ts (MIT)
package editor_common

// Embedded with `using` in every part of a text model.
Text_Model_Part :: struct {
	is_disposed: bool,
}

text_model_part_assert_not_disposed :: proc(p: ^Text_Model_Part, loc := #caller_location) {
	assert(!p.is_disposed, "TextModelPart is disposed!", loc)
}
