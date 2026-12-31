// Ported from vscode/src/vs/workbench/services/themes/browser/fileIconThemeData.ts (MIT)
// Themes for the icons of files and folders. The document of VS Code is read as it is; instead of a style sheet with one class per
// name, application_file_icon looks the icon up, and themed_icon_apply shows it.
package workbench

import "base:runtime"
import "core:bytes"
import "core:compress/zlib"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:platform"
import "hc:theming"

ICON_THEME_BUILT_IN :: "default" // the drawings of the package `icons`
ICON_THEME_NONE :: "none"

File_Icon_Kind :: enum u8 {
	File,
	Folder,
	Root_Folder, // of a workspace
}

// One icon of an installed theme: an image, a shape in the text colour, or a character of a font. Borrowed until on_did_change_icons.
Themed_Icon :: struct {
	image:       string, // a file: PNG, JPEG or SVG
	is_mask:     bool, // only the shape of the image counts, in the text colour
	character:   string16,
	font_family: string,
	font_size:   string, // CSS; relative to the text around it
	color:       string, // CSS; "" = that of the text
}

Icon_Theme_Info :: struct {
	name:                  string, // the value of workbench.iconTheme that is in use
	built_in:              bool, // draw the icons with the package `icons`
	has_file_icons:        bool,
	has_folder_icons:      bool, // false in the built-in theme: a tree shows only its arrows
	hides_explorer_arrows: bool,
}

@(private = "file")
Definition :: struct {
	image, mask: string,
	character:   string16,
	color, font, size: string,
}

@(private = "file")
Associations :: struct {
	file, folder, folder_expanded, root_folder, root_folder_expanded: string,
	folder_names, folder_names_expanded, root_folder_names, root_folder_names_expanded: map[string]string,
	file_extensions, file_names, language_ids: map[string]string,
}

@(private = "file")
Variant :: enum u8 {
	Base,
	Light,
	High_Contrast,
}

@(private = "file")
Font :: struct {
	id, family, size: string,
	bytes:            []u8,
}

@(private)
Icon_Theme :: struct {
	arena:       runtime.Arena,
	info:        Icon_Theme_Info,
	definitions: map[string]Definition,
	sets:        [Variant]Associations,
	fonts:       []Font,
	current_color: bool,
	varies:      bool, // other icons for light or high contrast themes
}

// ---------------------------------------------------------------------------------------------------------------------
// Loading, on a worker

@(private = "file")
Load :: struct {
	name:       string,
	generation: int,
	unique:     int, // for the names of the fonts
}

@(private = "file")
next_unique: int

@(private = "file")
load_theme :: proc(l: ^Load) -> (theme: ^Icon_Theme, err: base.Error) {
	found, ok := installed_theme_find(.File_Icons, l.name, context.temp_allocator)
	if !ok do return nil, base.error_format(.Error, "It is not installed.")
	root, valid := read_json(found.path)
	if !valid do return nil, base.error_format(.Error, "The file '%s' is missing or broken.", found.path)
	t := sh_new(Icon_Theme)
	t.arena.backing_allocator = sh_heap()
	defer if err != nil do icon_theme_destroy(t)
	a := runtime.arena_allocator(&t.arena)
	folder := base.path_dirname(found.path)
	t.info.name = strings.clone(l.name, a)
	t.info.hides_explorer_arrows = sh_json_bool(root, "hidesExplorerArrows")
	t.current_color = sh_json_bool(root, "usesCurrentColor")
	file_in :: proc(folder, path: string, a: runtime.Allocator) -> string {
		if path == "" do return ""
		full, _ := filepath.clean(joined(folder, "/", path), a)
		if base.IS_WINDOWS do full = base.path_normalize(full, a)
		return full
	}

	if list, is_list := base.js_object_get(root, "fonts").(^base.Js_Array); is_list {
		fonts := make([dynamic]Font, a)
		for v, i in list.items {
			o, is_object := v.(^base.Js_Object)
			if !is_object do continue
			f := Font{id = strings.clone(sh_text(base.js_object_get(o, "id")), a), size = font_size(sh_text(base.js_object_get(o, "size")), a)}
			f.family = fmt.aprintf("file-icons-%d-%d", l.unique, i, allocator = a)
			sources, has_sources := base.js_object_get(o, "src").(^base.Js_Array)
			if has_sources do for source in sources.items {
				x := source.(^base.Js_Object) or_continue
				data, read_error := os.read_entire_file(file_in(folder, sh_text(base.js_object_get(x, "path")), context.temp_allocator), a)
				if read_error != nil do continue
				f.bytes = data
				if strings.has_prefix(string(data), "wOFF") {
					f.bytes = woff_unpack(data, a) or_continue
				}
				break
			}
			if len(f.bytes) == 0 do return t, base.error_format(.Error, "The font '%s' cannot be read.", f.id)
			append(&fonts, f)
		}
		t.fonts = fonts[:]
	}

	t.definitions.allocator = a
	if list, has := base.js_object_get(root, "iconDefinitions").(^base.Js_Object); has {
		cursor: base.Js_Map_Cursor
		for id, v in base.js_map_next(&list.props, &cursor) {
			o := v.(^base.Js_Object) or_continue
			d := Definition {
				image = file_in(folder, sh_text(base.js_object_get(o, "iconPath")), a), mask = file_in(folder, sh_text(base.js_object_get(o, "iconMaskPath")), a),
				character = character(sh_text(base.js_object_get(o, "fontCharacter")), a), size = font_size(sh_text(base.js_object_get(o, "fontSize")), a),
				font = strings.clone(sh_text(base.js_object_get(o, "fontId")), a),
			}
			if text := sh_text(base.js_object_get(o, "fontColor")); strings.has_prefix(text, "#") do if _, is_color := theming.parse_color(text); is_color do d.color = strings.clone(text, a)
			t.definitions[strings.clone(id, a)] = d
		}
	}
	read_associations(t, root, .Base, a)
	if light, has := base.js_object_get(root, "light").(^base.Js_Object); has do read_associations(t, light, .Light, a)
	if contrast, has := base.js_object_get(root, "highContrast").(^base.Js_Object); has do read_associations(t, contrast, .High_Contrast, a)
	return t, nil
}

@(private)
icon_theme_destroy :: proc(t: ^Icon_Theme) {
	if t == nil do return
	runtime.arena_destroy(&t.arena)
	free(t, sh_heap())
}

@(private = "file")
read_associations :: proc(t: ^Icon_Theme, o: ^base.Js_Object, variant: Variant, a: runtime.Allocator) {
	x := &t.sets[variant]
	text :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator) -> string {return strings.clone(sh_text(base.js_object_get(o, key)), a)}
	table :: proc(o: ^base.Js_Object, key: string, a: runtime.Allocator) -> (out: map[string]string) {
		out.allocator = a
		list, ok := base.js_object_get(o, key).(^base.Js_Object)
		if !ok do return
		cursor: base.Js_Map_Cursor
		for name, v in base.js_map_next(&list.props, &cursor) do if id := sh_text(v); id != "" do out[strings.to_lower(name, a)] = strings.clone(id, a)
		return
	}
	x.file, x.folder, x.folder_expanded = text(o, "file", a), text(o, "folder", a), text(o, "folderExpanded", a)
	x.root_folder, x.root_folder_expanded = text(o, "rootFolder", a), text(o, "rootFolderExpanded", a)
	if x.root_folder == "" do x.root_folder = x.folder
	if x.root_folder_expanded == "" do x.root_folder_expanded = x.folder_expanded
	x.folder_names, x.folder_names_expanded = table(o, "folderNames", a), table(o, "folderNamesExpanded", a)
	x.root_folder_names, x.root_folder_names_expanded = table(o, "rootFolderNames", a), table(o, "rootFolderNamesExpanded", a)
	x.file_extensions, x.file_names, x.language_ids = table(o, "fileExtensions", a), table(o, "fileNames", a), table(o, "languageIds", a)
	if json, ok := x.language_ids["json"]; ok && "jsonc" not_in x.language_ids do x.language_ids["jsonc"] = json
	files := x.file != "" || len(x.file_extensions) + len(x.file_names) + len(x.language_ids) > 0
	folders := x.folder != "" || x.folder_expanded != "" || x.root_folder != "" || x.root_folder_expanded != "" ||
		len(x.folder_names) + len(x.folder_names_expanded) + len(x.root_folder_names) + len(x.root_folder_names_expanded) > 0
	if files do t.info.has_file_icons = true
	if folders do t.info.has_folder_icons = true
	if variant != .Base && (files || folders) do t.varies = true
}

// "\E001" as in CSS, or the character itself.
@(private = "file")
character :: proc(text: string, a: runtime.Allocator) -> string16 {
	if strings.has_prefix(text, "\\") {
		if code, ok := strconv.parse_u64_of_base(strings.trim_space(text[1:]), 16); ok && code > 0 && code <= 0x10FFFF do return base.string_to_utf16(fmt.tprintf("%r", rune(code)), a)
	}
	return base.string_to_utf16(text, a)
}

// Only what cannot be anything but a size.
@(private = "file")
font_size :: proc(text: string, a: runtime.Allocator) -> string {
	for c in text do switch c {
	case '0' ..= '9', 'a' ..= 'z', 'A' ..= 'Z', '.', '%', '+', '-', '_':
	case: return ""
	}
	return strings.clone(text, a)
}

// WOFF 1 is a font whose tables are compressed one by one. The system reads the plain form.
@(private = "file")
woff_unpack :: proc(data: []u8, a: runtime.Allocator) -> (out: []u8, ok: bool) {
	HEADER, ENTRY :: 44, 20
	u16_at :: proc(b: []u8, at: int) -> int {return int(endian.unchecked_get_u16be(b[at:]))}
	u32_at :: proc(b: []u8, at: int) -> int {return int(endian.unchecked_get_u32be(b[at:]))}
	if len(data) < HEADER do return
	count := u16_at(data, 12)
	if count == 0 || len(data) < HEADER + count * ENTRY do return
	size := 12 + count * 16
	for i in 0 ..< count {
		entry := data[HEADER + i * ENTRY:]
		offset, packed_size, full := u32_at(entry, 4), u32_at(entry, 8), u32_at(entry, 12)
		if packed_size > full || offset > len(data) || packed_size > len(data) - offset || full > 64 * platform.MB do return
		size += (full + 3) &~ 3
	}
	if size > 128 * platform.MB do return
	font := make([]u8, size, a)
	copy(font, data[4:8]) // the kind of font
	power, range := 0, 1
	for range * 2 <= count do power, range = power + 1, range * 2
	endian.unchecked_put_u16be(font[4:], u16(count))
	endian.unchecked_put_u16be(font[6:], u16(range * 16))
	endian.unchecked_put_u16be(font[8:], u16(power))
	endian.unchecked_put_u16be(font[10:], u16((count - range) * 16))
	at := 12 + count * 16
	for i in 0 ..< count {
		entry, record := data[HEADER + i * ENTRY:], font[12 + i * 16:]
		offset, packed_size, full := u32_at(entry, 4), u32_at(entry, 8), u32_at(entry, 12)
		copy(record[:4], entry[:4]) // the tag
		copy(record[4:8], entry[16:20]) // the check sum
		endian.unchecked_put_u32be(record[8:], u32(at))
		endian.unchecked_put_u32be(record[12:], u32(full))
		source := data[offset:offset + packed_size]
		if packed_size == full do copy(font[at:], source)
		else {
			buffer: bytes.Buffer
			defer bytes.buffer_destroy(&buffer)
			if err := zlib.inflate(source, &buffer, expected_output_size = full); err != nil || len(bytes.buffer_to_bytes(&buffer)) != full do return nil, false
			copy(font[at:], bytes.buffer_to_bytes(&buffer))
		}
		at += (full + 3) &~ 3
	}
	return font, true
}

// ---------------------------------------------------------------------------------------------------------------------
// The theme in use

// Follows the setting, or the preview of the picker. `reload`: the files may be others.
@(private)
icon_theme_update :: proc(t: ^Theme_Manager, reload := false) {
	name := t.icon_preview if t.icon_preview != "" else platform.configuration_service_get_string(t.app.services.configuration, "workbench.iconTheme", ICON_THEME_BUILT_IN)
	installed := false
	for x in application_installed_themes_of(t) do if x.kind == .File_Icons && x.name == name do installed = true
	if !installed && name != ICON_THEME_NONE do name = ICON_THEME_BUILT_IN
	if name == t.icon_name && !reload do return
	sh_assign(&t.icon_name, name)
	t.icon_generation += 1
	if !installed {
		icon_theme_use(t, nil)
		return
	}
	next_unique += 1
	l := sh_new(Load)
	l^ = {sh_clone(name), t.icon_generation, next_unique}
	p := base.promise_from_job(l, proc(data: rawptr, _: ^base.Job) -> (^Icon_Theme, base.Error) {return load_theme((^Load)(data))})
	defer base.promise_release(p)
	_ = sh_then(p, l, proc(data: rawptr, theme: ^Icon_Theme, err: base.Error) {
		l := (^Load)(data)
		t := the_application.themes if the_application != nil else nil
		if t == nil || l.generation != t.icon_generation {
			icon_theme_destroy(theme)
			return
		}
		if err != nil {
			message := joined("Unable to load the file icon theme '", l.name, "': ", base.get_error_message(err))
			theme_report(t, message, message)
			return // the one on the screen stays
		}
		icon_theme_use(t, theme)
	}, proc(data: rawptr) {
		l := (^Load)(data)
		sh_drop(l.name)
		free(l, sh_heap())
	})
}

// nil = the built-in one, or none.
@(private = "file")
icon_theme_use :: proc(t: ^Theme_Manager, theme: ^Icon_Theme) {
	old := t.icon_theme
	t.icon_theme = theme
	for w in t.app.windows do if w.doc != nil do icon_theme_add_fonts(t, w)
	base.fire(&t.on_did_change_icons, struct{}{})
	icon_theme_destroy(old)
}

// Every document has its own list of fonts.
@(private)
icon_theme_add_fonts :: proc(t: ^Theme_Manager, w: ^Workbench) {
	if t.icon_theme == nil do return
	for f in t.icon_theme.fonts do if !dom.register_font(w.doc, f.family, f.bytes) {
		message := joined("The system cannot use the font '", f.id, "' of the file icon theme '", t.icon_theme.info.name, "'.")
		theme_report(t, message, message)
	}
}

// Other colours: icons for light or high contrast themes may differ.
@(private)
icon_theme_scheme_changed :: proc(t: ^Theme_Manager) {
	if t.icon_theme != nil && t.icon_theme.varies do base.fire(&t.on_did_change_icons, struct{}{})
}

// What to show; `application().themes.on_did_change_icons` tells about changes.
application_icon_theme :: proc() -> Icon_Theme_Info {
	t := the_application.themes if the_application != nil else nil
	if t == nil do return {name = ICON_THEME_BUILT_IN, built_in = true, has_file_icons = true}
	if t.icon_theme != nil do return t.icon_theme.info
	if t.icon_name == ICON_THEME_NONE do return {name = ICON_THEME_NONE}
	return {name = ICON_THEME_BUILT_IN, built_in = true, has_file_icons = true}
}

// The icon of a path in an installed theme. `language` is the id of the file's language, if known. False: the theme has none, or the
// built-in theme is in use (application_icon_theme().built_in), whose drawings are icons.file_icon_for_path and icons.folder_icon.
application_file_icon :: proc(path: string, kind := File_Icon_Kind.File, expanded := false, language := "") -> (icon: Themed_Icon, ok: bool) {
	manager := the_application.themes if the_application != nil else nil
	if manager == nil || manager.icon_theme == nil do return
	t := manager.icon_theme
	a := context.temp_allocator
	name := strings.to_lower(base.path_basename(path), a)
	parent := strings.to_lower(base.path_basename(base.path_dirname(path)), a)
	order := [2]^Associations{nil, &t.sets[.Base]}
	#partial switch manager.color_theme.data.theme.type {
	case .Light: order[0] = &t.sets[.Light]
	case .High_Contrast_Dark, .High_Contrast_Light: order[0] = &t.sets[.High_Contrast]
	}
	// "parent/name" is more specific than "name"
	in_table :: proc(table: map[string]string, parent, name: string) -> string {
		if len(table) == 0 do return ""
		if id, found := table[joined(parent, "/", name)]; found do return id
		return table[name] or_else ""
	}
	id := ""
	search: switch kind {
	case .File:
		for x in order do if x != nil do if id = in_table(x.file_names, parent, name); id != "" do break search
		for c, i in transmute([]u8)name do if c == '.' {
			for x in order do if x != nil do if id = in_table(x.file_extensions, parent, name[i + 1:]); id != "" do break search
		}
		if language != "" do for x in order do if x != nil do if id = x.language_ids[strings.to_lower(language, a)] or_else ""; id != "" do break search
		for x in order do if x != nil do if id = x.file; id != "" do break search
	case .Folder, .Root_Folder:
		root := kind == .Root_Folder
		if expanded {
			for x in order do if x != nil do if id = in_table(x.root_folder_names_expanded if root else x.folder_names_expanded, parent, name); id != "" do break search
			for x in order do if x != nil do if id = x.root_folder_expanded if root else x.folder_expanded; id != "" do break search
		}
		for x in order do if x != nil do if id = in_table(x.root_folder_names if root else x.folder_names, parent, name); id != "" do break search
		for x in order do if x != nil do if id = x.root_folder if root else x.folder; id != "" do break search
	}
	d := t.definitions[id] or_return
	switch {
	case d.image != "" && !(t.current_color && d.mask != ""): icon.image, icon.is_mask = d.image, t.current_color
	case d.mask != "": icon.image, icon.is_mask = d.mask, true
	case len(d.character) > 0:
		icon.character, icon.color, icon.font_size = d.character, d.color, d.size
		if len(t.fonts) == 0 do return {}, false
		font := t.fonts[0]
		for f in t.fonts do if f.id == d.font && d.font != "" do font = f
		icon.font_family = font.family
		if icon.font_size == "" do icon.font_size = font.size if font.size != "" else "150%"
	case: return {}, false
	}
	return icon, true
}

// Shows an icon in an element of its own, which has no other content; nil clears it. The element has the size of an icon.
themed_icon_apply :: proc(el: ^dom.Element, icon: Maybe(Themed_Icon)) {
	x, has := icon.?
	set :: proc(el: ^dom.Element, on: bool, prop: dom.Prop, value: string) {
		if on do dom.style_set(el, prop, value)
		else do dom.style_remove(el, prop)
	}
	image := has && x.image != ""
	url := ""
	if image {
		quoted, _ := strings.replace_all(x.image, `\`, `\\`, context.temp_allocator)
		quoted, _ = strings.replace_all(quoted, `"`, `\"`, context.temp_allocator)
		url = joined(`url("`, quoted, `")`)
	}
	background, mask := image && !x.is_mask, image && x.is_mask
	set(el, background, .Background_Image, url)
	set(el, background, .Background_Size, "contain")
	set(el, background, .Background_Position, "center")
	set(el, background, .Background_Repeat, "no-repeat")
	set(el, mask, .Mask_Image, url)
	set(el, mask, .Mask_Size, "contain")
	set(el, mask, .Mask_Position, "center")
	set(el, mask, .Mask_Repeat, "no-repeat")
	set(el, mask, .Background_Color, "currentColor")
	text := has && len(x.character) > 0
	set(el, text, .Font_Family, x.font_family)
	set(el, text, .Font_Size, x.font_size)
	set(el, text && x.color != "", .Color, x.color)
	dom.set_text(el, x.character if text else "")
}
