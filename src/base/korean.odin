// Ported from vscode/src/vs/base/common/naturalLanguage/korean.ts (MIT)
package base

// The keys of a qwerty layout that type each modern jamo.
@(private = "file", rodata)
MODERN_CONSONANTS := [19]string{
	"r", "R", "s", "e", "E", "f", "a", "q", "Q", "t", "T", "d", "w", "W", "c", "z",
	"x", "v", "g",
}

@(private = "file", rodata)
MODERN_VOWELS := [21]string{
	"k", "o", "i", "O", "j", "p", "u", "P", "h", "hk", "ho", "hl", "y", "n", "nj", "np",
	"nl", "b", "m", "ml", "l",
}

@(private = "file", rodata)
MODERN_FINAL_CONSONANTS := [27]string{
	"r", "R", "rt", "s", "sw", "sg", "e", "f", "fr", "fa", "fq", "ft", "fx", "fv", "fg", "a",
	"q", "qt", "t", "T", "d", "w", "c", "z", "x", "v", "g",
}

@(private = "file", rodata)
COMPATIBILITY_JAMO := [51]string{
	"r", "R", "rt", "s", "sw", "sg", "e", "E", "f", "fr", "fa", "fq", "ft", "fx", "fv", "fg",
	"a", "q", "Q", "qt", "t", "T", "d", "w", "W", "c", "z", "x", "v", "g", "k", "o",
	"i", "O", "j", "p", "u", "P", "h", "hk", "ho", "hl", "y", "n", "nj", "np", "nl", "b",
	"m", "ml", "l",
}

Korean_Alt_Chars :: [dynamic; 8]u8

// Gets alternative Korean characters for the character code. This will return the ascii character code(s) that a Hangul
// character may have been input with using a qwerty layout; empty if there are none.
// This only aims to cover modern (not archaic) Hangul syllables.
get_korean_alt_chars :: proc(code: int) -> (codes: Korean_Alt_Chars) {
	add :: proc(codes: ^Korean_Alt_Chars, table: []string, index: int) {
		if index >= 0 && index < len(table) do append(codes, table[index])
	}
	switch code {
	case 0x1100 ..< 0x1161: add(&codes, MODERN_CONSONANTS[:], code - 0x1100) // Initial consonants
	case 0x1161 ..< 0x11A8: add(&codes, MODERN_VOWELS[:], code - 0x1161)
	case 0x11A8 ..< 0x1200: add(&codes, MODERN_FINAL_CONSONANTS[:], code - 0x11A8)
	case 0x3131 ..< 0x3190: add(&codes, COMPATIBILITY_JAMO[:], code - 0x3131)
	case 0xAC00 ..= 0xD7A3:
		// Hangul Syllables: all three indexes are inside the tables of modern jamo
		index := code - 0xAC00
		add(&codes, MODERN_CONSONANTS[:], index / 588)
		add(&codes, MODERN_VOWELS[:], index % 588 / 28)
		// Index 0 represents no final consonant
		add(&codes, MODERN_FINAL_CONSONANTS[:], index % 28 - 1)
	}
	return
}
