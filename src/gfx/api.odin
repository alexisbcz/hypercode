// OS-neutral contract between the native host (gfx) and the retained UI tree (dom).
// Units are logical points, origin top-left, y down. Colors are linear-alpha, non-premultiplied sRGB in 0..1.
package gfx

Vec2 :: [2]f32
Color :: [4]f32
Rect :: struct { x, y, w, h: f32 }
Corners :: [4]f32 // top-left, top-right, bottom-right, bottom-left

Font :: distinct u32    // 0 = invalid
Texture :: distinct u32 // 0 = invalid

Font_Style :: enum u8 { Normal, Italic }
Font_Desc :: struct {
	families:       []string, // first installed one wins; "monospace", "system-ui" are aliases
	size:           f32,
	weight:         int, // 100..900
	style:          Font_Style,
	features:       string, // CSS font-feature-settings syntax
	variations:     string, // CSS font-variation-settings syntax
	letter_spacing: f32,
}
Font_Metrics :: struct { ascent, descent, leading, x_height, cap_height, underline_position, underline_thickness: f32 }

// One shaped glyph. `cluster` is the UTF-16 offset of its source text.
Glyph :: struct { id: u32, font: Font, cluster: int, pos: Vec2, advance: f32 }
// Owned by the caller; free with run_destroy.
Glyph_Run :: struct { glyphs: []Glyph, width: f32 }

Line_Style :: enum u8 { Solid, Dashed, Dotted, Double, Wavy }

Cmd_Rect :: struct { rect: Rect, radii: Corners, fill: Color, border_widths: [4]f32, border_colors: [4]Color, border_style: Line_Style }
Cmd_Shadow :: struct { rect: Rect, radii: Corners, offset: Vec2, blur, spread: f32, color: Color, inset: bool }
Cmd_Glyphs :: struct { origin: Vec2, glyphs: []Glyph, color: Color } // origin is on the baseline
Cmd_Line :: struct { from, to: Vec2, width: f32, color: Color, style: Line_Style }
Cmd_Image :: struct { rect, uv: Rect, texture: Texture, tint: Color, radii: Corners }
Cmd_Path :: struct { points: []Vec2, contours: []int, color: Color, even_odd: bool } // flattened, filled
Gradient_Stop :: struct { offset: f32, color: Color }
Cmd_Gradient :: struct { rect: Rect, radii: Corners, from, to: Vec2, stops: []Gradient_Stop }
Cmd_Push_Clip :: struct { rect: Rect, radii: Corners }
Cmd_Pop_Clip :: struct {}
Cmd_Push_Transform :: struct { m: [6]f32 } // a b c d tx ty
Cmd_Pop_Transform :: struct {}
Cmd_Push_Opacity :: struct { opacity: f32 }
Cmd_Pop_Opacity :: struct {}

Command :: union {
	Cmd_Rect, Cmd_Shadow, Cmd_Glyphs, Cmd_Line, Cmd_Image, Cmd_Path, Cmd_Gradient,
	Cmd_Push_Clip, Cmd_Pop_Clip, Cmd_Push_Transform, Cmd_Pop_Transform, Cmd_Push_Opacity, Cmd_Pop_Opacity,
}

Modifier :: enum u8 { Shift, Ctrl, Alt, Meta, Caps_Lock }
Modifiers :: bit_set[Modifier; u8]
Mouse_Button :: enum u8 { Left, Middle, Right, Back, Forward }
Mouse_Buttons :: bit_set[Mouse_Button; u8]

Key_Event :: struct {
	down, repeat: bool,
	code: string, // DOM KeyboardEvent.code, e.g. "KeyA"
	key:  string, // DOM KeyboardEvent.key
	mods: Modifiers,
	// What the key types in the current layout with no modifiers, and with Shift only, whatever is held or composing now.
	// A dead key gives its accent as a character. Empty for keys that type nothing (Enter, arrows, F1, modifiers).
	// Borrowed like all strings here: clone them to keep them after the callback.
	key_unmodified, key_shifted: string,
	// Sides of the held modifiers; both sides may be down. Their union is `mods` without Caps_Lock, which has no side.
	// A modifier whose side the OS does not report counts as left.
	left_mods, right_mods: Modifiers,
}
Text_Event :: struct { text: string16 } // committed text, after IME
Composition_Phase :: enum u8 { Start, Update, End }
Composition_Event :: struct { phase: Composition_Phase, text: string16, selection_start, selection_length: int }
Mouse_Kind :: enum u8 { Down, Up, Move, Enter, Leave }
Mouse_Event :: struct { kind: Mouse_Kind, pos: Vec2, button: Mouse_Button, buttons: Mouse_Buttons, mods: Modifiers, clicks: int }
Wheel_Event :: struct { pos, delta: Vec2, precise, momentum: bool, mods: Modifiers }
Resize_Event :: struct { size: Vec2, scale: f32 }
Focus_Event :: struct { focused: bool }
Appearance_Event :: struct { dark, high_contrast, reduced_motion: bool }
Drag_Phase :: enum u8 { Enter, Over, Leave, Drop }
Drag_Event :: struct { phase: Drag_Phase, pos: Vec2, paths: []string, text: string16, mods: Modifiers }
Close_Event :: struct {}   // the user asked to close; the window stays open until window_destroy
Frame_Event :: struct { time: f64 } // display-link tick, only after window_request_frame

// Strings and slices are borrowed for the duration of the callback.
Event :: union {
	Key_Event, Text_Event, Composition_Event, Mouse_Event, Wheel_Event, Resize_Event, Focus_Event,
	Appearance_Event, Drag_Event, Close_Event, Frame_Event,
}

Cursor :: enum u8 { Default, Pointer, Text, Vertical_Text, Crosshair, Move, Grab, Grabbing, Not_Allowed, Col_Resize, Row_Resize, Nwse_Resize, Nesw_Resize, Copy, Alias, Wait, None }

Window :: struct {} // opaque; the host allocates a larger private struct behind this pointer
Window_Desc :: struct {
	title: string, size, min_size: Vec2, position: Maybe(Vec2),
	hidden_titlebar: bool, // content extends below the traffic lights
	user: rawptr,
	on_event: proc(user: rawptr, w: ^Window, e: Event) -> bool, // true = handled
}

// Implemented by the gfx package with exactly these signatures:
//   app_init() -> bool; app_run(); app_quit(); app_post(data: rawptr, call: proc(data: rawptr))   (app_post: any thread)
//   window_create(Window_Desc) -> ^Window; window_destroy(^Window); window_request_frame(^Window)
//   window_present(^Window, commands: []Command, clear: Color); window_size(^Window) -> (Vec2, f32)
//   window_set_title / _set_cursor / _set_ime_rect(^Window, Rect) / _set_ime_enabled(^Window, bool)
//   font_get(Font_Desc) -> Font (interned); font_metrics(Font) -> Font_Metrics
//   shape(Font, text: string16, allocator) -> Glyph_Run (with font fallback); run_destroy(^Glyph_Run, allocator)
//   texture_create(w, h: int, rgba: []u8) -> Texture; texture_update; texture_destroy
//   clipboard_read_text(allocator) -> string16; clipboard_write_text(string16)
