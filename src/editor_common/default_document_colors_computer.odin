// Ported from vscode/src/vs/editor/common/languages/defaultDocumentColorsComputer.ts (MIT)
package editor_common

import "hc:base"
import "hc:regex"

// allow-list of what may be a color; the parameters are validated afterwards
@(private = "file")
INITIAL_VALIDATION :: `\b(rgb|rgba|hsl|hsla)(\([0-9\s,.\%\/]*\))|^(#)([A-Fa-f0-9]{3})(?=[\s'";,)]|$)|^(#)([A-Fa-f0-9]{4})(?=[\s'";,)]|$)|^(#)([A-Fa-f0-9]{6})(?=[\s'";,)]|$)|^(#)([A-Fa-f0-9]{8})(?=[\s'";,)]|$)|(?<=['"\s])(#)([A-Fa-f0-9]{3})(?=[\s'";,)]|$)|(?<=['"\s])(#)([A-Fa-f0-9]{4})(?=[\s'";,)]|$)|(?<=['"\s])(#)([A-Fa-f0-9]{6})(?=[\s'";,)]|$)|(?<=['"\s])(#)([A-Fa-f0-9]{8})(?=[\s'";,)]|$)`

@(private = "file")
BYTE :: `(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9][0-9]|[0-9])`
@(private = "file")
SEPARATOR :: `\s*[\s,]\s*`
@(private = "file")
ALPHA_SEPARATOR :: `\s*(?:[\s,]|[\s]*\/)\s*`
@(private = "file")
HUE :: `((?:360(?:\.0+)?|(?:36[0]|3[0-5][0-9]|[12][0-9][0-9]|[1-9]?[0-9])(?:\.\d+)?))`
@(private = "file")
PERCENT :: `(100(?:\.0+)?|\d{1,2}[.]\d*|\d{1,2})%`

@(private = "file")
Color_Function :: enum u8 {
	Rgb,
	Rgba,
	Hsl,
	Hsla,
}

// Comma-separated values and the space-separated syntax of CSS Color Level 4.
@(private = "file")
PARAMETERS := [Color_Function]string {
	.Rgb  = `^\(\s*` + BYTE + SEPARATOR + BYTE + SEPARATOR + BYTE + `\s*\)$`,
	.Rgba = `^\(\s*` + BYTE + SEPARATOR + BYTE + SEPARATOR + BYTE + ALPHA_SEPARATOR + `(0[.][0-9]+|[.][0-9]+|[01][.]|[01])\s*\)$`,
	.Hsl  = `^\(\s*` + HUE + SEPARATOR + PERCENT + SEPARATOR + PERCENT + `\s*\)$`,
	.Hsla = `^\(\s*` + HUE + SEPARATOR + PERCENT + SEPARATOR + PERCENT + ALPHA_SEPARATOR + `(0[.][0-9]+|[.][0-9]+|[01][.]0*|[01])\s*\)$`,
}

@(private = "file")
to_color :: proc(c: base.Color) -> Languages_Color {
	return {red = f64(c.rgba.r) / 255, green = f64(c.rgba.g) / 255, blue = f64(c.rgba.b) / 255, alpha = f64(c.rgba.a)}
}

// All colors that the document writes as #hex, rgb(), rgba(), hsl() or hsla(). Runs in a job, see editor_worker.odin.
compute_default_document_colors :: proc(model: ^Worker_Text_Model, job: ^base.Job = nil, allocator := context.allocator) -> []Color_Information {
	result := make([dynamic]Color_Information, allocator)
	program, err := regex.compile(INITIAL_VALIDATION, {.Global, .Multiline}, context.allocator)
	assert(err.kind == .None)
	defer regex.program_destroy(program)
	parameter_programs: [Color_Function]^regex.Program // compiled when needed
	defer for p in parameter_programs do if p != nil do regex.program_destroy(p)
	matcher, parameter_matcher: regex.Matcher
	regex.matcher_init(&matcher, context.allocator)
	regex.matcher_init(&parameter_matcher, context.allocator)
	defer regex.matcher_destroy(&matcher)
	defer regex.matcher_destroy(&parameter_matcher)
	if job != nil do matcher.cancel = &job.cancelled
	matcher.step_budget = -1

	text := regex.input(model.text)
	r := regex.Regex{program = program, matcher = &matcher}
	for {
		match, status := regex.regex_exec(&r, text)
		if status != .Match do break
		scheme, parameters: regex.Capture = {-1, -1}, {-1, -1}
		for c in match.captures[1:] do if c.start >= 0 {
			if scheme.start < 0 do scheme = c
			else {
				parameters = c
				break
			}
		}
		if scheme.start < 0 || parameters.start < 0 || parameters.start == parameters.end do continue
		start := worker_text_model_position_at(model, match.captures[0].start)
		length := match.captures[0].end - match.captures[0].start
		info := Color_Information{range = {start.line_number, start.column, start.line_number, start.column + length}}

		function: Color_Function
		switch model.text[scheme.start:scheme.end] {
		case "#":
			hex := base.utf16_to_string(model.text[scheme.start:parameters.end], context.temp_allocator)
			color := base.color_css_parse_hex(hex) or_continue
			info.color = to_color(color)
			append(&result, info)
			continue
		case "rgb": function = .Rgb
		case "rgba": function = .Rgba
		case "hsl": function = .Hsl
		case "hsla": function = .Hsla
		}
		if parameter_programs[function] == nil {
			parameter_programs[function], err = regex.compile(PARAMETERS[function], {.Multiline}, context.allocator)
			assert(err.kind == .None)
		}
		parameter_text := model.text[parameters.start:parameters.end]
		found, parameter_status := regex.exec(&parameter_matcher, parameter_programs[function], regex.input(parameter_text))
		if parameter_status != .Match do continue
		values := [4]f64{3 = 1}
		for c, i in found.captures[1:] do values[i], _, _ = js_string_to_number(parameter_text[c.start:c.end])
		switch function {
		case .Rgb, .Rgba:
			info.color = {red = values[0] / 255, green = values[1] / 255, blue = values[2] / 255, alpha = values[3]}
		case .Hsl, .Hsla:
			info.color = to_color(base.color_create(base.hsla_create(values[0], values[1] / 100, values[2] / 100, values[3])))
		}
		append(&result, info)
	}
	return result[:]
}
