// Computed styles and the property table: names, storage, inheritance and what a change invalidates.
package dom

import "core:mem"
import "core:reflect"
import "core:strings"
import "hc:gfx"

Color :: gfx.Color

Length_Kind :: enum u8 { Auto, Fixed, Min_Content, Max_Content, Fit_Content, None, Expr }
// Used value = px + pct * basis. `Expr` holds a non-linear min()/max()/clamp() of percentages.
Length :: struct {
	px:   f64,
	expr: ^Calc,
	pct:  f32,
	kind: Length_Kind,
}
Calc_Op :: enum u8 { Leaf, Add, Mul, Min, Max, Clamp, Round }
Calc :: struct {
	args: []Length,
	k:    f64, // Mul factor
	op:   Calc_Op,
}

Display :: enum u8 { Inline, Block, Inline_Block, Flex, Inline_Flex, Grid, Inline_Grid, Contents, None, Flow_Root, List_Item, Table, Table_Row, Table_Cell, Table_Row_Group, Table_Header_Group, Table_Footer_Group, Inline_Table, Table_Caption }
Position :: enum u8 { Static, Relative, Absolute, Fixed, Sticky }
Float :: enum u8 { None, Left, Right }
Clear :: enum u8 { None, Left, Right, Both }
Overflow :: enum u8 { Visible, Hidden, Clip, Auto, Scroll }
Border_Style :: enum u8 { None, Hidden, Solid, Dashed, Dotted, Double }
Flex_Direction :: enum u8 { Row, Column, Row_Reverse, Column_Reverse }
Flex_Wrap :: enum u8 { Nowrap, Wrap, Wrap_Reverse }
// One enum for all align-*/justify-* properties.
Align :: enum u8 { Normal, Auto, Stretch, Start, End, Center, Flex_Start, Flex_End, Baseline, Space_Between, Space_Around, Space_Evenly, Self_Start, Self_End, Left, Right }
Text_Align :: enum u8 { Start, End, Left, Right, Center, Justify }
Text_Transform :: enum u8 { None, Uppercase, Lowercase, Capitalize }
White_Space :: enum u8 { Normal, Nowrap, Pre, Pre_Wrap, Pre_Line, Break_Spaces }
Word_Break :: enum u8 { Normal, Break_All, Keep_All, Break_Word }
Overflow_Wrap :: enum u8 { Normal, Break_Word, Anywhere }
Direction :: enum u8 { Ltr, Rtl }
Visibility :: enum u8 { Visible, Hidden, Collapse }
Pointer_Events :: enum u8 { Auto, None, All, Visiblestroke, Visible, Painted }
User_Select :: enum u8 { Auto, None, Text, All, Contain }
Text_Overflow :: enum u8 { Clip, Ellipsis }
Vertical_Align :: enum u8 { Baseline, Sub, Super, Top, Middle, Bottom, Text_Top, Text_Bottom, Length }
Box_Area :: enum u8 { Border_Box, Padding_Box, Content_Box, Text }
Bg_Repeat :: enum u8 { Repeat, No_Repeat, Repeat_X, Repeat_Y }
List_Style :: enum u8 { Disc, Circle, Square, Decimal, None }
Container_Type :: enum u8 { Normal, Inline_Size, Size }
Scrollbar_Width :: enum u8 { Auto, Thin, None }
Scrollbar_Gutter :: enum u8 { Auto, Stable }
Box_Sizing :: enum u8 { Content_Box, Border_Box }
Image_Rendering :: enum u8 { Auto, Pixelated }
Unicode_Bidi :: enum u8 { Normal, Isolate, Embed, Bidi_Override, Plaintext }
Table_Layout :: enum u8 { Auto, Fixed }

Line_Height_Kind :: enum u8 { Normal, Number, Px }
Line_Height :: struct { value: f64, kind: Line_Height_Kind }

Decoration_Line :: enum u8 { Underline, Line_Through, Overline }
Decoration :: struct {
	color:     Color,
	thickness: f32, // 0 = from the font
	lines:     bit_set[Decoration_Line; u8],
	style:     gfx.Line_Style,
	current:   bool, // color follows currentColor
}

Paint_Kind :: enum u8 { None, Color, Current }
Svg_Paint :: struct { color: Color, kind: Paint_Kind }

Size_Kind :: enum u8 { Auto, Length, Contain, Cover }
Bg_Size :: struct { w, h: Length, kind: Size_Kind }

Gradient_Kind :: enum u8 { Linear, Radial, Conic }
Color_Stop :: struct { color: Color, pos: Length } // pos.kind Auto = evenly spaced
Image :: struct {
	url:       Atom, // 0 = gradient
	stops:     []Color_Stop,
	angle:     f64, // radians, 0 = to top
	corner:    [2]i8, // "to right bottom"; {0,0} = use angle
	kind:      Gradient_Kind,
	repeating: bool,
}

Shadow :: struct { color: Color, x, y, blur, spread: f32, inset: b32 }

Transform_Kind :: enum u8 { Translate, Scale, Rotate, Skew, Matrix }
Transform_Op :: struct { v: [6]f32, pct: [2]f32, kind: Transform_Kind }
Transform :: struct { ops: [5]Transform_Op, n: u8 }

Track_Kind :: enum u8 { Auto, Length, Min_Content, Max_Content, Fr }
Track_Size :: struct { len: Length, fr: f64, kind: Track_Kind }
Track :: struct { min, max: Track_Size, fit: Length, is_fit: b8, auto_fill, auto_fit: b8, name: Atom }
Track_List :: struct { tracks: []Track, subgrid: bool }
Area :: struct { name: Atom, r0, c0, r1, c1: i32 }
Area_Map :: struct { areas: []Area, rows, cols: i32 }
Grid_Line_Kind :: enum u8 { Auto, Line, Span, Name }
Grid_Line :: struct { n: i32, name: Atom, kind: Grid_Line_Kind }

Content_Kind :: enum u8 { Text, Attr, Url }
Content_Piece :: struct { atom: Atom, kind: Content_Kind }
Content_Mode :: enum u8 { Normal, None, List }

Easing_Kind :: enum u8 { Linear, Bezier, Steps }
Step_Pos :: enum u8 { End, Start, None, Both }
Easing :: struct { p: [4]f64, steps: i32, kind: Easing_Kind, pos: Step_Pos }
Transition :: struct { easing: Easing, duration, delay: f64, prop: Prop, all: b32 }
Fill_Mode :: enum u8 { None, Forwards, Backwards, Both }
Anim_Direction :: enum u8 { Normal, Reverse, Alternate, Alternate_Reverse }
Anim_Spec :: struct {
	easing:          Easing,
	duration, delay: f64,
	iterations:      f64, // +inf = infinite
	name:            Atom,
	fill:            Fill_Mode,
	direction:       Anim_Direction,
	paused:          b8,
}

Contain_Flag :: enum u8 { Layout, Paint, Size, Style, Inline_Size }
Contain :: bit_set[Contain_Flag; u8]

Text_Wrap :: enum u8 { Wrap, Nowrap }

// Inherited properties. Compared bytewise to stop restyling of descendants early.
Inherited :: struct {
	color:             Color,
	caret_color:       Svg_Paint, // None = auto
	fill, stroke:      Svg_Paint,
	stroke_width:      f32,
	font_size:         f32,
	font_family:       []Atom,
	font_features:     Atom,
	font_variations:   Atom,
	line_height:       Line_Height,
	letter_spacing:    f32,
	word_spacing:      f32,
	font_weight:       i32,
	tab_size:          f32,
	text_indent:       Length,
	deco:              Decoration, // propagated text decoration
	font_style:        gfx.Font_Style,
	tabular_nums:      bool,
	text_align:        Text_Align,
	text_transform:    Text_Transform,
	white_space:       White_Space,
	word_break:        Word_Break,
	overflow_wrap:     Overflow_Wrap,
	direction:         Direction,
	visibility:        Visibility,
	cursor:            gfx.Cursor,
	cursor_auto:       bool,
	pointer_events:    Pointer_Events,
	user_select:       User_Select,
	list_style:        List_Style,
	image_rendering:   Image_Rendering,
	scheme_light:      bool, // color-scheme allows light
	scheme_dark:       bool,
	border_spacing:    f32,
	border_collapse:   b8,
	fill_even_odd:     b8,
}

Style :: struct {
	using inh:        Inherited,
	display:          Display,
	position:         Position,
	float:            Float,
	clear:            Clear,
	box_sizing:       Box_Sizing,
	overflow_x:       Overflow,
	overflow_y:       Overflow,
	unicode_bidi:     Unicode_Bidi,
	z_auto:           bool,
	z_index:          i32,
	width, height:    Length,
	min_width, min_height: Length, // Auto = automatic minimum
	max_width, max_height: Length, // None = no limit
	inset:            [4]Length, // top right bottom left
	margin:           [4]Length,
	padding:          [4]Length,
	border_width:     [4]f32,
	border_color:     [4]Color,
	border_style:     [4]Border_Style,
	radius:           [4]Length, // top-left, top-right, bottom-right, bottom-left
	outline_color:    Color,
	outline_width:    f32,
	outline_offset:   f32,
	outline_style:    Border_Style,
	bg_color:         Color,
	bg_image:         []Image,
	bg_size:          Bg_Size,
	bg_pos:           [2]Length,
	bg_repeat:        Bg_Repeat,
	bg_clip:          Box_Area,
	bg_origin:        Box_Area,
	mask_repeat:      Bg_Repeat,
	mask_image:       []Image,
	mask_size:        Bg_Size,
	mask_pos:         [2]Length,
	shadows:          []Shadow,
	opacity:          f32,
	transform:        Transform,
	translate:        [2]Length,
	scale:            [2]f32,
	rotate:           f32,
	origin:           [2]Length,
	flex_direction:   Flex_Direction,
	flex_wrap:        Flex_Wrap,
	justify_content:  Align,
	align_content:    Align,
	align_items:      Align,
	align_self:       Align,
	justify_items:    Align,
	justify_self:     Align,
	flex_grow:        f32,
	flex_shrink:      f32,
	flex_basis:       Length,
	order:            i32,
	row_gap:          Length,
	column_gap:       Length,
	grid_cols:        Track_List,
	grid_rows:        Track_List,
	grid_auto_cols:   []Track,
	grid_auto_rows:   []Track,
	grid_areas:       Area_Map,
	grid_line:        [4]Grid_Line, // row-start, column-start, row-end, column-end
	grid_flow_column: bool,
	grid_dense:       bool,
	vertical_align:   Vertical_Align,
	text_overflow:    Text_Overflow,
	vertical_len:     f32,
	content:          []Content_Piece,
	content_mode:     Content_Mode,
	contain:          Contain,
	container_type:   Container_Type,
	will_change:      bool, // forces a stacking context
	isolate:          bool,
	clip_all:         bool, // clip-path: inset(50%) and clip: rect(1px,1px,1px,1px)
	scrollbar_width:  Scrollbar_Width,
	scrollbar_gutter: Scrollbar_Gutter,
	appearance_none:  bool,
	table_layout:     Table_Layout,
	resize_:          bool,
	container_name:   Atom,
	transitions:      []Transition,
	animations:       []Anim_Spec,
	scrollbar_color:  [2]Svg_Paint, // thumb, track; None = default
	fill_opacity:     f32,
	stroke_opacity:   f32,
	own_deco:         Decoration, // declared here; inh.deco is the propagated one
	// bookkeeping, not compared
	id:               u64,
	parent_id:        u64,
	vars:             ^Vars,
	matches:          ^Match_List,
	refs:             i32,
	cached:           bool,
	uses_container:   bool,
	uses_viewport:    bool,
	color_set:        Color_Set,
}
Color_Field :: enum u8 { Border_Top, Border_Right, Border_Bottom, Border_Left, Outline, Deco }
Color_Set :: bit_set[Color_Field; u8]

// Longhands first, then shorthands. Names map to CSS by replacing _ with -.
Prop :: enum u8 {
	None,
	Color, Caret_Color, Fill, Stroke, Stroke_Width, Font_Size, Font_Family, Font_Feature_Settings, Font_Variation_Settings,
	Line_Height, Letter_Spacing, Word_Spacing, Font_Weight, Tab_Size, Text_Indent, Font_Style, Font_Variant_Numeric,
	Text_Align, Text_Transform, White_Space, Word_Break, Overflow_Wrap, Direction, Visibility, Cursor, Pointer_Events, User_Select,
	List_Style_Type, Image_Rendering, Color_Scheme, Border_Spacing, Border_Collapse, Fill_Rule,
	Text_Decoration_Line, Text_Decoration_Color, Text_Decoration_Style, Text_Decoration_Thickness,
	Display, Position, Float, Clear, Box_Sizing, Overflow_X, Overflow_Y, Unicode_Bidi, Z_Index,
	Width, Height, Min_Width, Min_Height, Max_Width, Max_Height, Top, Right, Bottom, Left,
	Margin_Top, Margin_Right, Margin_Bottom, Margin_Left, Padding_Top, Padding_Right, Padding_Bottom, Padding_Left,
	Border_Top_Width, Border_Right_Width, Border_Bottom_Width, Border_Left_Width,
	Border_Top_Style, Border_Right_Style, Border_Bottom_Style, Border_Left_Style,
	Border_Top_Color, Border_Right_Color, Border_Bottom_Color, Border_Left_Color,
	Border_Top_Left_Radius, Border_Top_Right_Radius, Border_Bottom_Right_Radius, Border_Bottom_Left_Radius,
	Outline_Color, Outline_Width, Outline_Offset, Outline_Style,
	Background_Color, Background_Image, Background_Size, Background_Position, Background_Repeat, Background_Clip, Background_Origin,
	Mask_Image, Mask_Size, Mask_Position, Mask_Repeat,
	Box_Shadow, Opacity, Transform, Translate, Scale, Rotate, Transform_Origin,
	Flex_Direction, Flex_Wrap, Justify_Content, Align_Content, Align_Items, Align_Self, Justify_Items, Justify_Self,
	Flex_Grow, Flex_Shrink, Flex_Basis, Order, Row_Gap, Column_Gap,
	Grid_Template_Columns, Grid_Template_Rows, Grid_Auto_Columns, Grid_Auto_Rows, Grid_Template_Areas,
	Grid_Row_Start, Grid_Column_Start, Grid_Row_End, Grid_Column_End, Grid_Auto_Flow,
	Vertical_Align, Text_Overflow, Content, Contain, Container_Type, Container_Name, Will_Change, Isolation, Clip_Path, Clip,
	Scrollbar_Width, Scrollbar_Gutter, Scrollbar_Color, Appearance, Table_Layout, Resize,
	Transition, Animation, Fill_Opacity, Stroke_Opacity,
	// expressed through the lists above
	Transition_Property, Transition_Duration, Transition_Delay, Transition_Timing_Function,
	Animation_Name, Animation_Duration, Animation_Delay, Animation_Timing_Function, Animation_Iteration_Count,
	Animation_Direction, Animation_Fill_Mode, Animation_Play_State,
	// shorthands
	All, Font, Margin, Padding, Inset, Border, Border_Top, Border_Right, Border_Bottom, Border_Left, Border_Width, Border_Style, Border_Color,
	Border_Block, Border_Inline, Border_Radius, Outline, Background, Mask, Overflow, Flex, Flex_Flow, Gap, Grid_Area, Grid_Row, Grid_Column,
	Grid_Template, Place_Content, Place_Items, Place_Self, Text_Decoration, Container, List_Style, Text_Wrap, White_Space_Collapse,
	Margin_Block, Margin_Inline, Padding_Block, Padding_Inline, Inset_Block, Inset_Inline,
	Custom, // --name; the name is in Decl.custom
	Ignored, // known, but without native meaning
}

// What a change of a property requires.
Effect :: enum u8 { Layout, Inset, Paint, Composite, Stacking, Text }
Effects :: bit_set[Effect; u8]

@(private)
Interp :: enum u8 { Discrete, F32, Color, Color_Lazy, Length, Length2, Transform, Svg_Paint, Line_Height, Vec2 }

@(private)
Prop_Info :: struct {
	offset, size: u16,
	inherited:    bool,
	interp:       Interp,
	effects:      Effects,
}

@(private)
prop_info: [Prop]Prop_Info
@(private = "file")
prop_names: map[Atom]Prop
@(private)
LAST_LONGHAND :: Prop.Stroke_Opacity

@(private)
initial_style: Style

@(private = "file")
reg :: proc(p: Prop, offset: uintptr, size: int, effects: Effects, interp := Interp.Discrete, inherited := false) {
	prop_info[p] = {u16(offset), u16(size), inherited, interp, effects}
}

@(private = "file")
reg4 :: proc(ps: [4]Prop, offset: uintptr, size: int, effects: Effects, interp := Interp.Discrete) {
	for p, i in ps do reg(p, offset + uintptr(i * size), size, effects, interp)
}

px :: proc(v: f64) -> Length {return {px = v, kind = .Fixed}}
pct :: proc(v: f64) -> Length {return {pct = f32(v / 100), kind = .Fixed}} // pct(50) is 50%

prop_name :: proc(p: Prop, allocator := context.temp_allocator) -> string {return enum_css_name(p, allocator)}

@(private)
enum_css_name :: proc(v: $T, allocator := context.temp_allocator) -> string {
	n, _ := reflect.enum_name_from_value(v)
	s, _ := strings.replace_all(strings.to_lower(n, allocator), "_", "-", allocator)
	return s
}

@(private)
props_init :: proc() {
	if prop_names != nil do return
	prop_names = make(map[Atom]Prop, 512, heap())
	for p in Prop do if p != .None && p != .Custom && p != .Ignored do prop_names[atom(prop_name(p))] = p
	alias :: proc(name: string, p: Prop) {prop_names[atom(name)] = p}
	alias("word-wrap", .Overflow_Wrap)
	alias("text-wrap-mode", .Text_Wrap)
	alias("grid-gap", .Gap)
	alias("grid-row-gap", .Row_Gap)
	alias("grid-column-gap", .Column_Gap)
	alias("margin-block-start", .Margin_Top)
	alias("margin-block-end", .Margin_Bottom)
	alias("margin-inline-start", .Margin_Left)
	alias("margin-inline-end", .Margin_Right)
	alias("padding-block-start", .Padding_Top)
	alias("padding-block-end", .Padding_Bottom)
	alias("padding-inline-start", .Padding_Left)
	alias("padding-inline-end", .Padding_Right)
	alias("inset-block-start", .Top)
	alias("inset-block-end", .Bottom)
	alias("inset-inline-start", .Left)
	alias("inset-inline-end", .Right)
	alias("inline-size", .Width)
	alias("block-size", .Height)
	alias("min-inline-size", .Min_Width)
	alias("min-block-size", .Min_Height)
	alias("max-inline-size", .Max_Width)
	alias("max-block-size", .Max_Height)
	for n in ([]string{"user-select", "mask-image", "mask-size", "mask-position", "mask-repeat", "mask", "appearance", "box-sizing",
		"transform", "transition", "animation", "box-shadow", "mask-origin"}) {
		if p, ok := prop_names[atom(n)]; ok do alias(strings.concatenate({"-webkit-", n}, context.temp_allocator), p)
	}
	// Without native meaning: compositor, touch and engine hints. Listed in docs/gaps/dom.md.
	for n in ([]string{"touch-action", "text-rendering", "-webkit-font-smoothing", "-moz-osx-font-smoothing", "-webkit-app-region", "app-region",
		"overscroll-behavior", "overscroll-behavior-x", "overscroll-behavior-y", "overflow-anchor", "caret-animation", "-webkit-touch-callout",
		"text-size-adjust", "-webkit-text-size-adjust", "text-spacing-trim", "text-underline-position", "text-underline-offset", "zoom",
		"font-variant", "font-display", "font-kerning", "font-optical-sizing", "font-variant-ligatures", "box-decoration-break",
		"-webkit-box-decoration-break", "backface-visibility", "perspective", "scroll-behavior", "speak", "-ms-user-select", "-moz-user-select",
		"-webkit-tap-highlight-color", "forced-color-adjust", "stroke-linecap", "stroke-linejoin", "stroke-dasharray", "stroke-dashoffset",
		"backdrop-filter", "-webkit-backdrop-filter", "filter", "mix-blend-mode", "object-fit", "content-visibility", "scroll-margin", "interpolate-size",
		"mask-origin", "mask-clip", "background-attachment", "quotes", "transform-box", "transform-style", "text-shadow", "hyphens"}) {
		if atom(n) not_in prop_names do prop_names[atom(n)] = .Ignored
	}

	i0 := offset_of(Style, inh)
	T :: Effects{.Layout, .Text}
	P :: Effects{.Paint}
	L :: Effects{.Layout}
	reg(.Color, i0 + offset_of(Inherited, color), size_of(Color), P, .Color, true)
	reg(.Caret_Color, i0 + offset_of(Inherited, caret_color), size_of(Svg_Paint), P, .Svg_Paint, true)
	reg(.Fill, i0 + offset_of(Inherited, fill), size_of(Svg_Paint), P, .Svg_Paint, true)
	reg(.Stroke, i0 + offset_of(Inherited, stroke), size_of(Svg_Paint), P, .Svg_Paint, true)
	reg(.Stroke_Width, i0 + offset_of(Inherited, stroke_width), size_of(f32), P, .F32, true)
	reg(.Font_Size, i0 + offset_of(Inherited, font_size), size_of(f32), T, .F32, true)
	reg(.Font_Family, i0 + offset_of(Inherited, font_family), size_of([]Atom), T, .Discrete, true)
	reg(.Font_Feature_Settings, i0 + offset_of(Inherited, font_features), size_of(Atom), T, .Discrete, true)
	reg(.Font_Variation_Settings, i0 + offset_of(Inherited, font_variations), size_of(Atom), T, .Discrete, true)
	reg(.Line_Height, i0 + offset_of(Inherited, line_height), size_of(Line_Height), L, .Line_Height, true)
	reg(.Letter_Spacing, i0 + offset_of(Inherited, letter_spacing), size_of(f32), T, .F32, true)
	reg(.Word_Spacing, i0 + offset_of(Inherited, word_spacing), size_of(f32), T, .F32, true)
	reg(.Font_Weight, i0 + offset_of(Inherited, font_weight), size_of(i32), T, .Discrete, true)
	reg(.Tab_Size, i0 + offset_of(Inherited, tab_size), size_of(f32), T, .F32, true)
	reg(.Text_Indent, i0 + offset_of(Inherited, text_indent), size_of(Length), L, .Length, true)
	reg(.Font_Style, i0 + offset_of(Inherited, font_style), size_of(gfx.Font_Style), T, .Discrete, true)
	reg(.Font_Variant_Numeric, i0 + offset_of(Inherited, tabular_nums), 1, T, .Discrete, true)
	reg(.Text_Align, i0 + offset_of(Inherited, text_align), 1, L, .Discrete, true)
	reg(.Text_Transform, i0 + offset_of(Inherited, text_transform), 1, T, .Discrete, true)
	reg(.White_Space, i0 + offset_of(Inherited, white_space), 1, T, .Discrete, true)
	reg(.Word_Break, i0 + offset_of(Inherited, word_break), 1, L, .Discrete, true)
	reg(.Overflow_Wrap, i0 + offset_of(Inherited, overflow_wrap), 1, L, .Discrete, true)
	reg(.Direction, i0 + offset_of(Inherited, direction), 1, L, .Discrete, true)
	reg(.Visibility, i0 + offset_of(Inherited, visibility), 1, P, .Discrete, true)
	reg(.Cursor, i0 + offset_of(Inherited, cursor), 2, {}, .Discrete, true)
	reg(.Pointer_Events, i0 + offset_of(Inherited, pointer_events), 1, {}, .Discrete, true)
	reg(.User_Select, i0 + offset_of(Inherited, user_select), 1, {}, .Discrete, true)
	reg(.List_Style_Type, i0 + offset_of(Inherited, list_style), 1, P, .Discrete, true)
	reg(.Image_Rendering, i0 + offset_of(Inherited, image_rendering), 1, P, .Discrete, true)
	reg(.Color_Scheme, i0 + offset_of(Inherited, scheme_light), 2, P, .Discrete, true)
	reg(.Border_Spacing, i0 + offset_of(Inherited, border_spacing), size_of(f32), L, .F32, true)
	reg(.Border_Collapse, i0 + offset_of(Inherited, border_collapse), 1, L, .Discrete, true)
	reg(.Fill_Rule, i0 + offset_of(Inherited, fill_even_odd), 1, P, .Discrete, true)
	// The four decoration longhands share one struct; Text_Decoration_Line carries the comparison.
	reg(.Text_Decoration_Line, offset_of(Style, own_deco), size_of(Decoration), P)

	reg(.Display, offset_of(Style, display), 1, {.Layout, .Stacking, .Text})
	reg(.Position, offset_of(Style, position), 1, {.Layout, .Stacking})
	reg(.Float, offset_of(Style, float), 1, L)
	reg(.Clear, offset_of(Style, clear), 1, L)
	reg(.Box_Sizing, offset_of(Style, box_sizing), 1, L)
	reg(.Overflow_X, offset_of(Style, overflow_x), 1, {.Layout, .Stacking})
	reg(.Overflow_Y, offset_of(Style, overflow_y), 1, {.Layout, .Stacking})
	reg(.Unicode_Bidi, offset_of(Style, unicode_bidi), 1, L)
	reg(.Z_Index, offset_of(Style, z_auto), int(offset_of(Style, z_index) + size_of(i32) - offset_of(Style, z_auto)), {.Stacking, .Paint})
	reg(.Width, offset_of(Style, width), size_of(Length), L, .Length)
	reg(.Height, offset_of(Style, height), size_of(Length), L, .Length)
	reg(.Min_Width, offset_of(Style, min_width), size_of(Length), L, .Length)
	reg(.Min_Height, offset_of(Style, min_height), size_of(Length), L, .Length)
	reg(.Max_Width, offset_of(Style, max_width), size_of(Length), L, .Length)
	reg(.Max_Height, offset_of(Style, max_height), size_of(Length), L, .Length)
	reg4({.Top, .Right, .Bottom, .Left}, offset_of(Style, inset), size_of(Length), {.Inset}, .Length)
	reg4({.Margin_Top, .Margin_Right, .Margin_Bottom, .Margin_Left}, offset_of(Style, margin), size_of(Length), L, .Length)
	reg4({.Padding_Top, .Padding_Right, .Padding_Bottom, .Padding_Left}, offset_of(Style, padding), size_of(Length), L, .Length)
	reg4({.Border_Top_Width, .Border_Right_Width, .Border_Bottom_Width, .Border_Left_Width}, offset_of(Style, border_width), size_of(f32), L, .F32)
	reg4({.Border_Top_Style, .Border_Right_Style, .Border_Bottom_Style, .Border_Left_Style}, offset_of(Style, border_style), 1, L)
	reg4({.Border_Top_Color, .Border_Right_Color, .Border_Bottom_Color, .Border_Left_Color}, offset_of(Style, border_color), size_of(Color), P, .Color)
	reg4({.Border_Top_Left_Radius, .Border_Top_Right_Radius, .Border_Bottom_Right_Radius, .Border_Bottom_Left_Radius}, offset_of(Style, radius), size_of(Length), P, .Length)
	reg(.Outline_Color, offset_of(Style, outline_color), size_of(Color), P, .Color)
	reg(.Outline_Width, offset_of(Style, outline_width), size_of(f32), P, .F32)
	reg(.Outline_Offset, offset_of(Style, outline_offset), size_of(f32), P, .F32)
	reg(.Outline_Style, offset_of(Style, outline_style), 1, P)
	reg(.Background_Color, offset_of(Style, bg_color), size_of(Color), P, .Color)
	reg(.Background_Image, offset_of(Style, bg_image), size_of([]Image), P)
	reg(.Background_Size, offset_of(Style, bg_size), size_of(Bg_Size), P)
	reg(.Background_Position, offset_of(Style, bg_pos), size_of([2]Length), P, .Length2)
	reg(.Background_Repeat, offset_of(Style, bg_repeat), 1, P)
	reg(.Background_Clip, offset_of(Style, bg_clip), 1, P)
	reg(.Background_Origin, offset_of(Style, bg_origin), 1, P)
	reg(.Mask_Image, offset_of(Style, mask_image), size_of([]Image), P)
	reg(.Mask_Size, offset_of(Style, mask_size), size_of(Bg_Size), P)
	reg(.Mask_Position, offset_of(Style, mask_pos), size_of([2]Length), P, .Length2)
	reg(.Mask_Repeat, offset_of(Style, mask_repeat), 1, P)
	reg(.Box_Shadow, offset_of(Style, shadows), size_of([]Shadow), P)
	reg(.Opacity, offset_of(Style, opacity), size_of(f32), {.Composite}, .F32)
	reg(.Transform, offset_of(Style, transform), size_of(Transform), {.Composite}, .Transform)
	reg(.Translate, offset_of(Style, translate), size_of([2]Length), {.Composite}, .Length2)
	reg(.Scale, offset_of(Style, scale), size_of([2]f32), {.Composite}, .Vec2)
	reg(.Rotate, offset_of(Style, rotate), size_of(f32), {.Composite}, .F32)
	reg(.Transform_Origin, offset_of(Style, origin), size_of([2]Length), {.Composite}, .Length2)
	reg(.Flex_Direction, offset_of(Style, flex_direction), 1, L)
	reg(.Flex_Wrap, offset_of(Style, flex_wrap), 1, L)
	reg(.Justify_Content, offset_of(Style, justify_content), 1, L)
	reg(.Align_Content, offset_of(Style, align_content), 1, L)
	reg(.Align_Items, offset_of(Style, align_items), 1, L)
	reg(.Align_Self, offset_of(Style, align_self), 1, L)
	reg(.Justify_Items, offset_of(Style, justify_items), 1, L)
	reg(.Justify_Self, offset_of(Style, justify_self), 1, L)
	reg(.Flex_Grow, offset_of(Style, flex_grow), size_of(f32), L, .F32)
	reg(.Flex_Shrink, offset_of(Style, flex_shrink), size_of(f32), L, .F32)
	reg(.Flex_Basis, offset_of(Style, flex_basis), size_of(Length), L, .Length)
	reg(.Order, offset_of(Style, order), size_of(i32), L)
	reg(.Row_Gap, offset_of(Style, row_gap), size_of(Length), L, .Length)
	reg(.Column_Gap, offset_of(Style, column_gap), size_of(Length), L, .Length)
	reg(.Grid_Template_Columns, offset_of(Style, grid_cols), size_of(Track_List), L)
	reg(.Grid_Template_Rows, offset_of(Style, grid_rows), size_of(Track_List), L)
	reg(.Grid_Auto_Columns, offset_of(Style, grid_auto_cols), size_of([]Track), L)
	reg(.Grid_Auto_Rows, offset_of(Style, grid_auto_rows), size_of([]Track), L)
	reg(.Grid_Template_Areas, offset_of(Style, grid_areas), size_of(Area_Map), L)
	reg4({.Grid_Row_Start, .Grid_Column_Start, .Grid_Row_End, .Grid_Column_End}, offset_of(Style, grid_line), size_of(Grid_Line), L)
	reg(.Grid_Auto_Flow, offset_of(Style, grid_flow_column), 2, L)
	reg(.Vertical_Align, offset_of(Style, vertical_align), int(offset_of(Style, vertical_len) + size_of(f32) - offset_of(Style, vertical_align)), L)
	reg(.Text_Overflow, offset_of(Style, text_overflow), 1, L)
	reg(.Content, offset_of(Style, content), int(offset_of(Style, content_mode) + 1 - offset_of(Style, content)), {.Layout, .Text})
	reg(.Contain, offset_of(Style, contain), 1, {.Layout, .Stacking})
	reg(.Container_Type, offset_of(Style, container_type), 1, L)
	reg(.Container_Name, offset_of(Style, container_name), size_of(Atom), L)
	reg(.Will_Change, offset_of(Style, will_change), 1, {.Stacking, .Paint})
	reg(.Isolation, offset_of(Style, isolate), 1, {.Stacking, .Paint})
	reg(.Clip_Path, offset_of(Style, clip_all), 1, P)
	reg(.Clip, offset_of(Style, clip_all), 1, P)
	reg(.Scrollbar_Width, offset_of(Style, scrollbar_width), 1, L)
	reg(.Scrollbar_Gutter, offset_of(Style, scrollbar_gutter), 1, L)
	reg(.Scrollbar_Color, offset_of(Style, scrollbar_color), size_of([2]Svg_Paint), P)
	reg(.Appearance, offset_of(Style, appearance_none), 1, P)
	reg(.Table_Layout, offset_of(Style, table_layout), 1, L)
	reg(.Resize, offset_of(Style, resize_), 1, P)
	reg(.Transition, offset_of(Style, transitions), size_of([]Transition), {})
	reg(.Animation, offset_of(Style, animations), size_of([]Anim_Spec), {})
	reg(.Fill_Opacity, offset_of(Style, fill_opacity), size_of(f32), P, .F32)
	reg(.Stroke_Opacity, offset_of(Style, stroke_opacity), size_of(f32), P, .F32)

	s := &initial_style
	s.color = {0, 0, 0, 1}
	s.fill = {{0, 0, 0, 1}, .Color}
	s.stroke_width = 1
	s.font_size = 16
	s.font_family = intern_list([]Atom{atom("system-ui")})
	s.font_weight = 400
	s.tab_size = 8
	s.text_indent = px(0)
	s.cursor_auto = true
	s.scheme_light = true
	s.z_auto = true
	s.max_width.kind = .None
	s.max_height.kind = .None
	for i in 0 ..< 4 {
		s.margin[i] = px(0)
		s.padding[i] = px(0)
		s.radius[i] = px(0)
	}
	s.border_width = {3, 3, 3, 3}
	s.outline_width = 3
	s.bg_pos = {pct(0), pct(0)}
	s.mask_pos = s.bg_pos
	s.bg_origin = .Padding_Box
	s.opacity = 1
	s.translate = {px(0), px(0)}
	s.scale = {1, 1}
	s.origin = {pct(50), pct(50)}
	s.flex_shrink = 1
	s.align_self = .Auto
	s.justify_self = .Auto
	s.row_gap = px(0)
	s.column_gap = px(0)
	s.fill_opacity = 1
	s.stroke_opacity = 1
}

// Property from its CSS name; .None when unknown.
prop_from_name :: proc(name: string) -> Prop {
	props_init()
	a, ok := atom_find(name)
	if !ok do return .None
	return prop_from_atom(a)
}

@(private)
prop_from_atom :: proc(a: Atom) -> Prop {
	return prop_names[atom_lower(a)]
}

@(private)
prop_ptr :: proc(s: ^Style, p: Prop) -> rawptr {return rawptr(uintptr(s) + uintptr(prop_info[p].offset))}

@(private)
copy_prop :: proc(dst, src: ^Style, p: Prop) {
	mem.copy(prop_ptr(dst, p), prop_ptr(src, p), int(prop_info[p].size))
	#partial switch p {
	case .Border_Top_Color: copy_color_flag(dst, src, .Border_Top)
	case .Border_Right_Color: copy_color_flag(dst, src, .Border_Right)
	case .Border_Bottom_Color: copy_color_flag(dst, src, .Border_Bottom)
	case .Border_Left_Color: copy_color_flag(dst, src, .Border_Left)
	case .Outline_Color: copy_color_flag(dst, src, .Outline)
	}
}

@(private = "file")
copy_color_flag :: proc(dst, src: ^Style, f: Color_Field) {
	if f in src.color_set do dst.color_set += {f}
	else do dst.color_set -= {f}
}

@(private)
prop_equal :: proc(a, b: ^Style, p: Prop) -> bool {
	return mem.compare_ptrs(prop_ptr(a, p), prop_ptr(b, p), int(prop_info[p].size)) == 0
}

// Longhands set by a shorthand.
@(private)
shorthand_longhands :: proc(p: Prop) -> []Prop {
	@(static) margin := [?]Prop{.Margin_Top, .Margin_Right, .Margin_Bottom, .Margin_Left}
	@(static) padding := [?]Prop{.Padding_Top, .Padding_Right, .Padding_Bottom, .Padding_Left}
	@(static) inset := [?]Prop{.Top, .Right, .Bottom, .Left}
	@(static) border := [?]Prop{
		.Border_Top_Width, .Border_Top_Style, .Border_Top_Color, .Border_Right_Width, .Border_Right_Style, .Border_Right_Color,
		.Border_Bottom_Width, .Border_Bottom_Style, .Border_Bottom_Color, .Border_Left_Width, .Border_Left_Style, .Border_Left_Color,
	}
	@(static) border_block := [?]Prop{.Border_Top_Width, .Border_Top_Style, .Border_Top_Color, .Border_Bottom_Width, .Border_Bottom_Style, .Border_Bottom_Color}
	@(static) border_inline := [?]Prop{.Border_Left_Width, .Border_Left_Style, .Border_Left_Color, .Border_Right_Width, .Border_Right_Style, .Border_Right_Color}
	@(static) bw := [?]Prop{.Border_Top_Width, .Border_Right_Width, .Border_Bottom_Width, .Border_Left_Width}
	@(static) bs := [?]Prop{.Border_Top_Style, .Border_Right_Style, .Border_Bottom_Style, .Border_Left_Style}
	@(static) bc := [?]Prop{.Border_Top_Color, .Border_Right_Color, .Border_Bottom_Color, .Border_Left_Color}
	@(static) radius := [?]Prop{.Border_Top_Left_Radius, .Border_Top_Right_Radius, .Border_Bottom_Right_Radius, .Border_Bottom_Left_Radius}
	@(static) outline := [?]Prop{.Outline_Width, .Outline_Style, .Outline_Color}
	@(static) bg := [?]Prop{.Background_Color, .Background_Image, .Background_Size, .Background_Position, .Background_Repeat, .Background_Clip, .Background_Origin}
	@(static) mask := [?]Prop{.Mask_Image, .Mask_Size, .Mask_Position, .Mask_Repeat}
	@(static) overflow := [?]Prop{.Overflow_X, .Overflow_Y}
	@(static) flex := [?]Prop{.Flex_Grow, .Flex_Shrink, .Flex_Basis}
	@(static) flow := [?]Prop{.Flex_Direction, .Flex_Wrap}
	@(static) gap := [?]Prop{.Row_Gap, .Column_Gap}
	@(static) area := [?]Prop{.Grid_Row_Start, .Grid_Column_Start, .Grid_Row_End, .Grid_Column_End}
	@(static) row := [?]Prop{.Grid_Row_Start, .Grid_Row_End}
	@(static) col := [?]Prop{.Grid_Column_Start, .Grid_Column_End}
	@(static) tmpl := [?]Prop{.Grid_Template_Rows, .Grid_Template_Columns, .Grid_Template_Areas}
	@(static) place_c := [?]Prop{.Align_Content, .Justify_Content}
	@(static) place_i := [?]Prop{.Align_Items, .Justify_Items}
	@(static) place_s := [?]Prop{.Align_Self, .Justify_Self}
	@(static) container := [?]Prop{.Container_Name, .Container_Type}
	@(static) font := [?]Prop{.Font_Style, .Font_Weight, .Font_Size, .Line_Height, .Font_Family}
	@(static) list := [?]Prop{.List_Style_Type}
	@(static) mb := [?]Prop{.Margin_Top, .Margin_Bottom}
	@(static) mi := [?]Prop{.Margin_Left, .Margin_Right}
	@(static) pb := [?]Prop{.Padding_Top, .Padding_Bottom}
	@(static) pi := [?]Prop{.Padding_Left, .Padding_Right}
	@(static) ib := [?]Prop{.Top, .Bottom}
	@(static) ii := [?]Prop{.Left, .Right}
	@(static) ws := [?]Prop{.White_Space}
	@(static) deco := [?]Prop{.Text_Decoration_Line}
	@(static) trans := [?]Prop{.Transition}
	@(static) anim := [?]Prop{.Animation}
	#partial switch p {
	case .Margin: return margin[:]
	case .Padding: return padding[:]
	case .Inset: return inset[:]
	case .Border: return border[:]
	case .Border_Top: return border[0:3]
	case .Border_Right: return border[3:6]
	case .Border_Bottom: return border[6:9]
	case .Border_Left: return border[9:12]
	case .Border_Block: return border_block[:]
	case .Border_Inline: return border_inline[:]
	case .Border_Width: return bw[:]
	case .Border_Style: return bs[:]
	case .Border_Color: return bc[:]
	case .Border_Radius: return radius[:]
	case .Outline: return outline[:]
	case .Background: return bg[:]
	case .Mask: return mask[:]
	case .Overflow: return overflow[:]
	case .Flex: return flex[:]
	case .Flex_Flow: return flow[:]
	case .Gap: return gap[:]
	case .Grid_Area: return area[:]
	case .Grid_Row: return row[:]
	case .Grid_Column: return col[:]
	case .Grid_Template: return tmpl[:]
	case .Place_Content: return place_c[:]
	case .Place_Items: return place_i[:]
	case .Place_Self: return place_s[:]
	case .Container: return container[:]
	case .Font: return font[:]
	case .List_Style: return list[:]
	case .Margin_Block: return mb[:]
	case .Margin_Inline: return mi[:]
	case .Padding_Block: return pb[:]
	case .Padding_Inline: return pi[:]
	case .Inset_Block: return ib[:]
	case .Inset_Inline: return ii[:]
	case .Text_Wrap, .White_Space_Collapse: return ws[:]
	case .Text_Decoration, .Text_Decoration_Color, .Text_Decoration_Style, .Text_Decoration_Thickness: return deco[:]
	case .Transition_Property, .Transition_Duration, .Transition_Delay, .Transition_Timing_Function: return trans[:]
	case .Animation_Name, .Animation_Duration, .Animation_Delay, .Animation_Timing_Function, .Animation_Iteration_Count,
	     .Animation_Direction, .Animation_Fill_Mode, .Animation_Play_State: return anim[:]
	}
	return nil
}

@(private)
style_diff :: proc(a, b: ^Style) -> (e: Effects) {
	for p in Prop(1) ..= LAST_LONGHAND {
		if prop_info[p].size == 0 do continue
		if !prop_equal(a, b, p) do e += prop_info[p].effects
	}
	// The zero-width border styles matter only through the used widths; both are Layout.
	return
}

// Used border width of a side.
@(private)
border_used :: proc(s: ^Style, side: int) -> f64 {
	return s.border_style[side] == .None || s.border_style[side] == .Hidden ? 0 : f64(s.border_width[side])
}
