// Languages of extensions: "contributes.languages" and the language-configuration.json files. Ported from
// vscode/src/vs/workbench/{services/language/common/languageService.ts,contrib/codeEditor/common/languageConfigurationExtensionPoint.ts} (MIT)
package wb_extensions

import "base:runtime"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:extensions"
import "hc:regex"

@(private)
Language_Configuration_File :: struct {
	language: string,
	config:   ^ec.Language_Configuration,
}

// Everything is made in `a`, or borrowed from the manifest.
@(private)
language_points :: proc(e: ^extensions.Extension, out: ^[dynamic]ec.Language_Extension_Point, configurations: ^[dynamic]Language_Configuration_File, a: runtime.Allocator) {
	for v in list_of(e.contributes, "languages") {
		o := v.(^base.Js_Object) or_continue
		p := ec.Language_Extension_Point {
			id = text_of(o, "id"), extensions = texts_of(o, "extensions", a), filenames = texts_of(o, "filenames", a), filename_patterns = texts_of(o, "filenamePatterns", a),
			first_line = text_of(o, "firstLine"), mimetypes = texts_of(o, "mimetypes", a),
		}
		if p.id == "" do continue
		if _, has := base.js_object_get(o, "aliases").(^base.Js_Array); has do p.aliases = texts_of(o, "aliases", a)
		if icon := object_of(o, "icon"); icon != nil {
			light, dark := package_file(e, text_of(icon, "light"), a), package_file(e, text_of(icon, "dark"), a)
			if light != "" && dark != "" do p.icon = ec.Language_Icon{base.uri_file(light, a), base.uri_file(dark, a)}
		}
		if path := package_file(e, text_of(o, "configuration"), a); path != "" {
			p.is_primary = true
			if text, ok := read_text(path); ok do if root := extensions.parse_object(text, a); root != nil {
				append(configurations, Language_Configuration_File{p.id, language_configuration(root, a)})
			}
		}
		append(out, p)
	}
}

@(private = "file")
to16 :: proc(v: base.Js_Value, a: runtime.Allocator) -> string16 {return base.string_to_utf16(v.(string) or_else "", a)}

@(private = "file")
pair :: proc(v: base.Js_Value, a: runtime.Allocator) -> (p: ec.Character_Pair, ok: bool) {
	list := v.(^base.Js_Array) or_return
	if len(list.items) != 2 do return
	p = {to16(list.items[0], a), to16(list.items[1], a)}
	return p, len(p[0]) > 0 && len(p[1]) > 0
}

@(private = "file")
pairs :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator) -> Maybe([]ec.Character_Pair) {
	list, ok := base.js_object_get(o, key).(^base.Js_Array)
	if !ok do return nil
	out := make([dynamic]ec.Character_Pair, a)
	for v in list.items do if p, valid := pair(v, a); valid do append(&out, p)
	return out[:]
}

// "pattern" or {"pattern": .., "flags": ..}. nil without one. Whether it is valid turns out at the first use.
@(private = "file")
pattern :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator) -> ^ec.Lazy_Reg_Exp {
	if o == nil do return nil
	source, flags: string
	#partial switch v in base.js_object_get(o, key) {
	case string: source = v
	case ^base.Js_Object: source, flags = text_of(v, "pattern"), text_of(v, "flags")
	}
	if source == "" do return nil
	set, err := regex.parse_flags(flags)
	if err.kind != .None do return nil
	source16 := base.string_to_utf16(source, context.temp_allocator)
	program, wrong := regex.compile(source16, set, context.temp_allocator)
	_ = program
	if wrong.kind != .None do return nil
	return ec.lazy_reg_exp_create(source16, set, a)
}

@(private)
language_configuration :: proc(o: ^base.Js_Object, a: runtime.Allocator) -> ^ec.Language_Configuration {
	c := new(ec.Language_Configuration, a)
	if comments := object_of(o, "comments"); comments != nil {
		rule: ec.Comment_Rule
		#partial switch v in base.js_object_get(comments, "lineComment") {
		case string: rule.line_comment = base.string_to_utf16(v, a)
		case ^base.Js_Object:
			rule.line_comment = base.string_to_utf16(text_of(v, "comment"), a)
			rule.line_comment_no_indent = base.js_object_get(v, "noIndent").(bool) or_else false
		}
		if block, ok := pair(base.js_object_get(comments, "blockComment"), a); ok do rule.block_comment = block
		c.comments = rule
	}
	c.brackets, c.colorized_bracket_pairs = pairs(o, "brackets", a), pairs(o, "colorizedBracketPairs", a)
	c.auto_close_before = to16(base.js_object_get(o, "autoCloseBefore"), a)
	c.word_pattern = pattern(o, "wordPattern", a)

	if list, ok := base.js_object_get(o, "autoClosingPairs").(^base.Js_Array); ok {
		out := make([dynamic]ec.Auto_Closing_Pair_Conditional, a)
		for v in list.items {
			p: ec.Auto_Closing_Pair_Conditional
			#partial switch x in v {
			case ^base.Js_Array:
				two, valid := pair(v, a)
				if !valid do continue
				p.open, p.close = two[0], two[1]
			case ^base.Js_Object:
				p.open, p.close = to16(base.js_object_get(x, "open"), a), to16(base.js_object_get(x, "close"), a)
				leave_out :: proc(p: ^ec.Auto_Closing_Pair_Conditional, name: string) {
					switch name {
					case "string": p.not_in_tokens += {.String}
					case "comment": p.not_in_tokens += {.Comment}
					case "regex": p.not_in_tokens += {.Regex}
					}
				}
				leave_out(&p, text_of(x, "notIn"))
				for name in list_of(x, "notIn") do leave_out(&p, name.(string) or_else "")
			}
			if len(p.open) > 0 && len(p.close) > 0 do append(&out, p)
		}
		c.auto_closing_pairs = out[:]
	}
	if list, ok := base.js_object_get(o, "surroundingPairs").(^base.Js_Array); ok {
		out := make([dynamic]ec.Auto_Closing_Pair, a)
		for v in list.items {
			p: ec.Auto_Closing_Pair
			#partial switch x in v {
			case ^base.Js_Array:
				two, valid := pair(v, a)
				if !valid do continue
				p = {two[0], two[1]}
			case ^base.Js_Object: p = {to16(base.js_object_get(x, "open"), a), to16(base.js_object_get(x, "close"), a)}
			}
			if len(p.open) > 0 && len(p.close) > 0 do append(&out, p)
		}
		c.surrounding_pairs = out[:]
	}

	if rules := object_of(o, "indentationRules"); rules != nil {
		increase, decrease := pattern(rules, "increaseIndentPattern", a), pattern(rules, "decreaseIndentPattern", a)
		if increase != nil && decrease != nil do c.indentation_rules = new_clone(ec.Indentation_Rule {
			decrease_indent_pattern = decrease, increase_indent_pattern = increase,
			indent_next_line_pattern = pattern(rules, "indentNextLinePattern", a), un_indented_line_pattern = pattern(rules, "unIndentedLinePattern", a),
		}, a)
	}
	if folding := object_of(o, "folding"); folding != nil {
		rules := ec.Folding_Rules{off_side = base.js_object_get(folding, "offSide").(bool) or_else false}
		markers := object_of(folding, "markers")
		if start, end := pattern(markers, "start", a), pattern(markers, "end", a); start != nil && end != nil do rules.markers = ec.Folding_Markers{start, end}
		c.folding = rules
	}
	if list, ok := base.js_object_get(o, "onEnterRules").(^base.Js_Array); ok {
		out := make([dynamic]ec.On_Enter_Rule, a)
		for v in list.items {
			x := v.(^base.Js_Object) or_continue
			action := object_of(x, "action")
			rule := ec.On_Enter_Rule{before_text = pattern(x, "beforeText", a), after_text = pattern(x, "afterText", a), previous_line_text = pattern(x, "previousLineText", a)}
			// A pattern that is there but wrong would otherwise count as "always"
			broken := rule.after_text == nil && base.js_object_get(x, "afterText") != nil || rule.previous_line_text == nil && base.js_object_get(x, "previousLineText") != nil
			if rule.before_text == nil || action == nil || broken do continue
			switch text_of(action, "indent") {
			case "indent": rule.action.indent_action = .Indent
			case "indentOutdent": rule.action.indent_action = .Indent_Outdent
			case "outdent": rule.action.indent_action = .Outdent
			}
			rule.action.append_text = to16(base.js_object_get(action, "appendText"), a)
			rule.action.remove_text = int(clamp(base.js_object_get(action, "removeText").(f64) or_else 0, 0, 1000))
			append(&out, rule)
		}
		c.on_enter_rules = out[:]
	}
	return c
}

// A file of the extension by its relative path; "" when there is none, or it would be somewhere else.
@(private)
package_file :: proc(e: ^extensions.Extension, path: string, a: runtime.Allocator) -> string {
	relative, ok := extensions.resolve_in_package("", path)
	return strings.concatenate({e.folder, "/", relative}, a) if ok else ""
}
