// Ported from vscode/src/vs/editor/common/tokenizationTextModelPart.ts (MIT)
// `ITokenizationTextModelPart` is `^Tokenization_Text_Model_Part` (tokenization_text_model_part_impl.odin).
package editor_common

Background_Tokenization_State :: enum u8 {
	In_Progress = 1,
	Completed   = 2,
}
