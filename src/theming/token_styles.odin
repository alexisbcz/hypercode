// Ported from vscode-textmate/src/theme.ts (MIT), vscode/src/vs/platform/theme/common/tokenClassificationRegistry.ts (MIT)
// and pierre/packages/highlights/lib/theme.ts (Apache-2.0)
// Turns the TextMate rules of a theme into styles for TextMate scopes, `highlights` tokens and semantic tokens.
package theming

import "core:strings"
import "hc:base"

// How well a selector matches; compared field by field, a later rule wins a tie.
@(private = "file")
Match_Rank :: struct {
	depth:   int, // position in the scope path, the innermost scope wins
	parts:   int, // number of dotted parts of the selector's last element
	parents: int, // number of parent scopes in the selector
	length:  int, // text length of the parents
}

@(private = "file")
rank_is_lower :: proc(a, b: Match_Rank) -> bool {
	if a.depth != b.depth do return a.depth < b.depth
	if a.parts != b.parts do return a.parts < b.parts
	if a.parents != b.parents do return a.parents < b.parents
	return a.length < b.length
}

@(private = "file")
matches_scope :: proc(scope, selector: string) -> bool {
	return strings.has_prefix(scope, selector) && (len(scope) == len(selector) || scope[len(selector)] == '.')
}

// Matches the selector "parent > parent scope" against the path that ends with path[depth].
@(private = "file")
match_selector :: proc(path: []string, depth: int, selector: string) -> (rank: Match_Rank, ok: bool) {
	last := strings.last_index_byte(selector, ' ')
	leaf := selector[last + 1:]
	if !matches_scope(path[depth], leaf) do return
	rank = {depth = depth, parts = strings.count(leaf, ".") + 1}
	rest := selector[:max(last, 0)]
	level := depth - 1
	for {
		rest = strings.trim_right_space(rest)
		if rest == "" do return rank, true
		at := strings.last_index_byte(rest, ' ')
		parent := rest[at + 1:]
		rest = rest[:max(at, 0)]
		must_match := parent == ">"
		if must_match {
			// `>`: the next scope must be the direct parent.
			rest = strings.trim_right_space(rest)
			if rest == "" do return {}, false
			at = strings.last_index_byte(rest, ' ')
			parent = rest[at + 1:]
			rest = rest[:max(at, 0)]
		}
		found := false
		for level >= 0 && !found {
			found = matches_scope(path[level], parent)
			level -= 1
			if must_match do break
		}
		if !found do return {}, false
		rank.parents += 1
		rank.length += len(parent)
	}
}

// What the theme says about a path of scopes, outermost first: {"source.ts", "string.quoted.single.ts"}. Color and font style
// are looked up independently, so a rule that only sets one of them inherits the other. Not ok when no rule matches; a rule
// without scopes (the theme's default) does not count as a match.
theme_match_scopes :: proc(t: ^Theme, path: []string) -> (style: Token_Style, ok: bool) {
	color, font: Match_Rank
	for &rule in t.token_rules do for selector in rule.scopes {
		if selector == "" do continue
		for depth := len(path) - 1; depth >= 0; depth -= 1 {
			rank := match_selector(path, depth, selector) or_continue
			ok = true
			if rule.foreground != "" && (!style.has_color || !rank_is_lower(rank, color)) {
				if c, valid := parse_color(rule.foreground); valid {
					color = rank
					style.color = c
					style.has_color = true
				}
			}
			if rule.has_font_style && (!style.has_font_style || !rank_is_lower(rank, font)) {
				font = rank
				style.font_style = rule.font_style
				style.has_font_style = true
			}
			break
		}
	}
	if .Bold in style.font_style do style.weight = 700
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Styles for the `highlights` package

// Where the style of a `highlights` token comes from in a VS Code theme. The first source that has a color wins. A source is
// a TextMate scope or, with a leading '@', a color id. Tokens that are not listed inherit from the name without its last
// part ("tag.doctype" from "tag"), like in Pierre Highlights.
@(private = "file")
Token_Source :: struct {
	token:   string,
	sources: []string,
	style:   Font_Styles, // used when the theme sets no font style
}

@(private = "file")
TOKEN_SOURCES := [?]Token_Source {
	{token = "attribute", sources = {"entity.other.attribute-name"}},
	{token = "boolean", sources = {"constant.language.boolean"}},
	{token = "comment", sources = {"comment"}},
	{token = "comment.doc", sources = {"comment.block.documentation"}},
	{token = "constant", sources = {"constant", "variable.other.constant"}},
	{token = "constructor", sources = {"entity.name.type.class", "entity.name.class", "support.class"}},
	{token = "diff.minus", sources = {"@gitDecoration.deletedResourceForeground", "markup.deleted"}},
	{token = "diff.plus", sources = {"@gitDecoration.addedResourceForeground", "markup.inserted"}},
	{token = "embedded", sources = {"@editor.foreground"}},
	{token = "emphasis", sources = {"markup.italic"}, style = {.Italic}},
	{token = "emphasis.strong", sources = {"markup.bold"}, style = {.Bold}},
	{token = "emphasis.strong.italic", sources = {"markup.bold"}, style = {.Bold, .Italic}},
	{token = "function", sources = {"entity.name.function", "support.function"}},
	{token = "function.method", sources = {"entity.name.function.member", "support.function"}},
	{token = "keyword", sources = {"keyword", "keyword.control"}},
	{token = "keyword.control", sources = {"keyword.control"}},
	{token = "keyword.declaration", sources = {"storage"}},
	{token = "keyword.import", sources = {"keyword.control.import"}},
	{token = "keyword.operator", sources = {"keyword.operator.logical"}},
	{token = "label", sources = {"entity.name.label", "entity.name.namespace"}},
	{token = "namespace", sources = {"entity.name.namespace", "entity.name.type.namespace", "entity.name.type.module"}},
	{token = "number", sources = {"constant.numeric"}},
	{token = "operator", sources = {"keyword.operator.logical"}},
	{token = "predictive", sources = {"@editorGhostText.foreground", "punctuation"}, style = {.Italic}},
	{token = "preproc", sources = {"meta.preprocessor", "keyword.control.directive"}},
	{token = "primary", sources = {"@textLink.foreground", "@focusBorder"}},
	{token = "property", sources = {"variable.other.property", "support.variable.property"}},
	{token = "property.json_key", sources = {"support.type.property-name.json"}},
	{token = "punctuation", sources = {"punctuation", "meta.brace"}},
	{token = "punctuation.special", sources = {"punctuation.definition.template-expression.begin", "punctuation.section.embedded.begin"}},
	{token = "selector", sources = {"entity.name.tag.css", "entity.name.tag"}},
	{token = "selector.class", sources = {"entity.other.attribute-name.class.css"}},
	{token = "selector.id", sources = {"entity.other.attribute-name.id.css"}},
	{token = "selector.pseudo", sources = {"entity.other.attribute-name.pseudo-class.css"}},
	{token = "string", sources = {"string"}},
	{token = "string.escape", sources = {"constant.character.escape"}},
	{token = "string.regex", sources = {"string.regexp"}},
	{token = "string.special", sources = {"constant.character.escape"}},
	{token = "string.special.symbol", sources = {"constant.other.symbol"}},
	{token = "tag", sources = {"entity.name.tag"}},
	{token = "tag.component.jsx", sources = {"support.class.component", "entity.name.type.class"}},
	{token = "text.literal", sources = {"markup.inline.raw.string.markdown", "string"}},
	{token = "title", sources = {"markup.heading.markdown", "entity.name.section"}, style = {.Bold}},
	{token = "type", sources = {"entity.name.type", "support.type"}},
	{token = "type.builtin", sources = {"support.type.primitive", "support.type"}},
	{token = "variable", sources = {"variable", "variable.other.readwrite"}},
	{token = "variable.parameter", sources = {"variable.parameter"}},
	{token = "variable.special", sources = {"variable.language"}},
	{token = "enum", sources = {"entity.name.type.enum", "entity.name.type"}},
	{token = "hint", sources = {"@editorInlayHint.foreground", "comment"}},
	{token = "link_text", sources = {"@textLink.foreground", "string.other.link.title.markdown"}},
	{token = "link_uri", sources = {"markup.underline.link.markdown"}},
	{token = "markup.strikethrough", sources = {"markup.strikethrough", "comment"}, style = {.Strikethrough}},
	{token = "variant", sources = {"constant"}},
	{token = "background", sources = {"@editor.background"}},
	{token = "foreground", sources = {"@editor.foreground"}},
}

@(private = "file")
find_token_source :: proc(name: string) -> ^Token_Source {
	for &source in TOKEN_SOURCES do if source.token == name do return &source
	return nil
}

@(private = "file")
resolve_token_style :: proc(t: ^Theme, name: string) -> (style: Token_Style) {
	key := name
	for {
		if source := find_token_source(key); source != nil {
			for from in source.sources {
				found: Token_Style
				if from[0] == '@' {
					found.color, found.has_color = theme_get_color(t, from[1:])
				} else {
					found, _ = theme_match_scopes(t, {from})
				}
				if !style.has_font_style && found.font_style != {} {
					style.font_style = found.font_style
					style.has_font_style = true
				}
				if found.has_color {
					style.color = found.color
					style.has_color = true
					break
				}
			}
			if !style.has_font_style && source.style != {} {
				style.font_style = source.style
				style.has_font_style = true
			}
			if style.has_color do break
		}
		dot := strings.last_index_byte(key, '.')
		if dot < 0 do break
		key = key[:dot]
	}
	// These tokens are defined by their style, whatever the theme says.
	switch name {
	case "emphasis.strong.italic": style.font_style += {.Bold, .Italic}
	case "markup.strikethrough": style.font_style += {.Strikethrough}
	}
	if .Bold in style.font_style do style.weight = 700
	return
}

// The token id of a `highlights` token name, or -1.
token_type_index :: proc(name: string) -> int {
	for token, i in TOKEN_TYPES do if token == name do return i
	return -1
}

@(private)
resolve_token_styles :: proc(t: ^Theme) {
	t.token_styles = {}
	for name, i in TOKEN_TYPES do if i > 0 do t.token_styles[i] = resolve_token_style(t, name)
}

// ---------------------------------------------------------------------------------------------------------------------
// Semantic tokens of language servers

// VS Code's defaults for themes without a rule: the scopes to look up, by token type and required modifiers.
@(private = "file")
Semantic_Default :: struct {
	type:      string,
	modifiers: []string,
	scopes:    []string,
}

@(private = "file")
SEMANTIC_DEFAULTS := [?]Semantic_Default {
	{"comment", {}, {"comment"}},
	{"string", {}, {"string"}},
	{"keyword", {}, {"keyword.control"}},
	{"number", {}, {"constant.numeric"}},
	{"regexp", {}, {"constant.regexp"}},
	{"operator", {}, {"keyword.operator"}},
	{"namespace", {}, {"entity.name.namespace"}},
	{"type", {}, {"entity.name.type", "support.type"}},
	{"struct", {}, {"entity.name.type.struct"}},
	{"class", {}, {"entity.name.type.class", "support.class"}},
	{"interface", {}, {"entity.name.type.interface"}},
	{"enum", {}, {"entity.name.type.enum"}},
	{"typeParameter", {}, {"entity.name.type.parameter"}},
	{"function", {}, {"entity.name.function", "support.function"}},
	{"member", {}, {}},
	{"method", {}, {"entity.name.function.member", "support.function"}},
	{"macro", {}, {"entity.name.function.preprocessor"}},
	{"variable", {}, {"variable.other.readwrite", "entity.name.variable"}},
	{"parameter", {}, {"variable.parameter"}},
	{"property", {}, {"variable.other.property"}},
	{"enumMember", {}, {"variable.other.enummember"}},
	{"event", {}, {"variable.other.event"}},
	{"decorator", {}, {"entity.name.decorator", "entity.name.function"}},
	{"label", {}, {}},
	{"variable", {"readonly"}, {"variable.other.constant"}},
	{"property", {"readonly"}, {"variable.other.constant.property"}},
	{"type", {"defaultLibrary"}, {"support.type"}},
	{"class", {"defaultLibrary"}, {"support.class"}},
	{"interface", {"defaultLibrary"}, {"support.class"}},
	{"variable", {"defaultLibrary"}, {"support.variable", "support.other.variable"}},
	{"variable", {"defaultLibrary", "readonly"}, {"support.constant"}},
	{"property", {"defaultLibrary"}, {"support.variable.property"}},
	{"property", {"defaultLibrary", "readonly"}, {"support.constant.property"}},
	{"function", {"defaultLibrary"}, {"support.function"}},
	{"member", {"defaultLibrary"}, {"support.function"}},
}

// The score of a selector for a token; -1 = no match.
@(private = "file")
score_selector :: proc(selector_type: string, selector_modifiers: []string, selector_language: string, type: string, modifiers: []string, language: string) -> int {
	score := 0
	if selector_language != "" {
		if selector_language != language do return -1
		score += 10
	}
	if selector_type != "*" {
		// The only type hierarchy of VS Code's registry: `member` is a `method`.
		if selector_type == type do score += 100
		else if type == "member" && selector_type == "method" do score += 99
		else do return -1
	}
	search: for wanted in selector_modifiers {
		for m in modifiers do if m == wanted do continue search
		return -1
	}
	return score + 100 * len(selector_modifiers)
}

// The style of a semantic token, e.g. ("variable", {"readonly"}, "typescript"). Color and font styles are decided
// independently by the best-matching rules; what the theme leaves open comes from VS Code's default scopes. Not ok when
// nothing matches: keep the syntax style. Whether to use semantic tokens at all is theme.semantic_highlighting.
theme_get_semantic_style :: proc(t: ^Theme, type: string, modifiers: []string, language := "") -> (style: Token_Style, ok: bool) {
	color_score := -1
	font_scores := [Font_Style]int{.Italic = -1, .Bold = -1, .Underline = -1, .Strikethrough = -1}
	apply :: proc(style: ^Token_Style, color_score: ^int, font_scores: ^[Font_Style]int, score: int, color: Color, has_color: bool, set, on: Font_Styles) {
		if has_color && score >= color_score^ {
			color_score^ = score
			style.color = color
			style.has_color = true
		}
		for f in set do if score >= font_scores[f] {
			font_scores[f] = score
			if f in on do style.font_style += {f}
			else do style.font_style -= {f}
		}
	}

	for &rule in t.semantic_rules {
		score := score_selector(rule.type, rule.modifiers, rule.language, type, modifiers, language)
		if score < 0 do continue
		ok = true
		color, has_color := parse_color(rule.foreground)
		apply(&style, &color_score, &font_scores, score, color, has_color, rule.set, rule.on)
	}
	// The defaults never replace what the theme decides.
	DECIDED :: max(int)
	if color_score >= 0 do color_score = DECIDED
	for &score in font_scores do if score >= 0 do score = DECIDED
	for &rule in SEMANTIC_DEFAULTS {
		score := score_selector(rule.type, rule.modifiers, "", type, modifiers, language)
		if score < 0 do continue
		for scope in rule.scopes {
			found := theme_match_scopes(t, {scope}) or_continue
			ok = true
			set := ~Font_Styles{} if found.has_font_style else {}
			apply(&style, &color_score, &font_scores, score, found.color, found.has_color, set, found.font_style)
			break
		}
	}
	for score in font_scores do if score >= 0 do style.has_font_style = true
	if .Bold in style.font_style do style.weight = 700
	return
}
