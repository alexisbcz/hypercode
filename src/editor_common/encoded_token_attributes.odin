// Ported from vscode/src/vs/editor/common/encodedTokenAttributes.ts (MIT)
//
// Upstream packs what a TextMate theme says about a token into 32 bits. Here `highlights` finds the tokens and the theme colours
// them, but the view, the bracket tree and semantic tokens still want one word per token, so the layout stays.
package editor_common

// 8 bits. Encoded with the Language_Id_Codec of the language service.
Language_Id :: enum u8 {
	Null       = 0,
	Plain_Text = 1,
}

Font_Style_Flag :: enum u8 {
	Italic        = 0,
	Bold          = 1,
	Underline     = 2,
	Strikethrough = 3,
}
Font_Style :: bit_set[Font_Style_Flag; u8]

// An index into the colour map of the tokenization registry. 9 bits as foreground, 8 bits as background.
Color_Id :: enum u16 {
	None               = 0,
	Default_Foreground = 1,
	Default_Background = 2,
}

COLOR_ID_NONE :: Color_Id.None
COLOR_ID_DEFAULT_FOREGROUND :: Color_Id.Default_Foreground
COLOR_ID_DEFAULT_BACKGROUND :: Color_Id.Default_Background

Standard_Token_Type :: enum u8 {
	Other   = 0,
	Comment = 1,
	String  = 2,
	Reg_Ex  = 3,
}

// - - - - - - - - - - - - - - - - - - - - - - -
//  3322 2222 2222 1111 1111 1100 0000 0000
//  1098 7654 3210 9876 5432 1098 7654 3210
//  bbbb bbbb ffff ffff fFFF FBTT LLLL LLLL
//   L = language id, T = token type, B = balanced bracket, F = font style, f = foreground, b = background
METADATA_LANGUAGEID_MASK: u32 : 0x0000_00FF
METADATA_TOKEN_TYPE_MASK: u32 : 0x0000_0300
METADATA_BALANCED_BRACKETS_MASK: u32 : 0x0000_0400
METADATA_FONT_STYLE_MASK: u32 : 0x0000_7800
METADATA_FOREGROUND_MASK: u32 : 0x00FF_8000
METADATA_BACKGROUND_MASK: u32 : 0xFF00_0000

METADATA_ITALIC_MASK: u32 : 0x0000_0800
METADATA_BOLD_MASK: u32 : 0x0000_1000
METADATA_UNDERLINE_MASK: u32 : 0x0000_2000
METADATA_STRIKETHROUGH_MASK: u32 : 0x0000_4000

// Semantic tokens cannot set the language id, so its bits say what they do set.
METADATA_SEMANTIC_USE_ITALIC: u32 : 0x01
METADATA_SEMANTIC_USE_BOLD: u32 : 0x02
METADATA_SEMANTIC_USE_UNDERLINE: u32 : 0x04
METADATA_SEMANTIC_USE_STRIKETHROUGH: u32 : 0x08
METADATA_SEMANTIC_USE_FOREGROUND: u32 : 0x10
METADATA_SEMANTIC_USE_BACKGROUND: u32 : 0x20

METADATA_LANGUAGEID_OFFSET :: 0
METADATA_TOKEN_TYPE_OFFSET :: 8
METADATA_BALANCED_BRACKETS_OFFSET :: 10
METADATA_FONT_STYLE_OFFSET :: 11
METADATA_FOREGROUND_OFFSET :: 15
METADATA_BACKGROUND_OFFSET :: 24

token_metadata_get_language_id :: proc(metadata: u32) -> Language_Id {
	return Language_Id(metadata & METADATA_LANGUAGEID_MASK)
}

token_metadata_get_token_type :: proc(metadata: u32) -> Standard_Token_Type {
	return Standard_Token_Type((metadata & METADATA_TOKEN_TYPE_MASK) >> METADATA_TOKEN_TYPE_OFFSET)
}

token_metadata_contains_balanced_brackets :: proc(metadata: u32) -> bool {
	return metadata & METADATA_BALANCED_BRACKETS_MASK != 0
}

token_metadata_get_font_style :: proc(metadata: u32) -> Font_Style {
	return transmute(Font_Style)u8((metadata & METADATA_FONT_STYLE_MASK) >> METADATA_FONT_STYLE_OFFSET)
}

token_metadata_get_foreground :: proc(metadata: u32) -> Color_Id {
	return Color_Id((metadata & METADATA_FOREGROUND_MASK) >> METADATA_FOREGROUND_OFFSET)
}

token_metadata_get_background :: proc(metadata: u32) -> Color_Id {
	return Color_Id((metadata & METADATA_BACKGROUND_MASK) >> METADATA_BACKGROUND_OFFSET)
}

Token_Presentation :: struct {
	foreground:    Color_Id,
	italic:        bool,
	bold:          bool,
	underline:     bool,
	strikethrough: bool,
}

// Replaces class names and inline styles.
token_metadata_get_presentation :: proc(metadata: u32) -> Token_Presentation {
	style := token_metadata_get_font_style(metadata)
	return {
		foreground = token_metadata_get_foreground(metadata),
		italic = .Italic in style,
		bold = .Bold in style,
		underline = .Underline in style,
		strikethrough = .Strikethrough in style,
	}
}

// `ILanguageIdCodec` of languages.ts.
Language_Id_Codec :: struct {
	data:               rawptr,
	encode_language_id: proc(data: rawptr, language_id: string) -> Language_Id,
	decode_language_id: proc(data: rawptr, language_id: Language_Id) -> string, // lives as long as the codec
}
