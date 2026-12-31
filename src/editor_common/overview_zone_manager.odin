// Ported from vscode/src/vs/editor/common/viewModel/overviewZoneManager.ts (MIT)
package editor_common

import "core:math"
import "core:slice"
import "core:strings"
import "hc:base"

@(private = "file")
MINIMUM_HEIGHT :: 4

Color_Zone :: struct {
	from:     int,
	to:       int,
	color_id: int,
}

color_zone_compare :: proc(a, b: Color_Zone) -> int {
	if a.color_id != b.color_id do return a.color_id - b.color_id
	if a.from != b.from do return a.from - b.from
	return a.to - b.to
}

// A zone in the overview ruler
Overview_Ruler_Zone :: struct {
	start_line_number: int,
	end_line_number:   int,
	height_in_lines:   int, // 0 = the height in lines is determined by `end_line_number`
	color:             string,
	color_zone:        Maybe(Color_Zone), // computed by overview_zone_manager_resolve_color_zones
}

overview_ruler_zone_compare :: proc(a, b: Overview_Ruler_Zone) -> int {
	if a.color != b.color do return base.text_less(a.color, b.color) ? -1 : 1
	if a.start_line_number != b.start_line_number do return a.start_line_number - b.start_line_number
	if a.height_in_lines != b.height_in_lines do return a.height_in_lines - b.height_in_lines
	return a.end_line_number - b.end_line_number
}

Overview_Zone_Manager :: struct {
	data:                         rawptr,
	get_vertical_offset_for_line: proc(data: rawptr, line_number: int) -> f64,
	zones:                        [dynamic]Overview_Ruler_Zone,
	color_zones_invalid:          bool,
	line_height:                  f64,
	dom_width:                    f64,
	dom_height:                   f64,
	outer_height:                 f64,
	pixel_ratio:                  f64,
	color_to_id:                  map[string]int, // owns the colors; 0 = no id assigned yet
	id_to_color:                  [dynamic]string, // [0] is ""
}

overview_zone_manager_init :: proc(
	m: ^Overview_Zone_Manager,
	data: rawptr,
	get_vertical_offset_for_line: proc(data: rawptr, line_number: int) -> f64,
) {
	allocator := context.allocator
	m^ = {
		data                         = data,
		get_vertical_offset_for_line = get_vertical_offset_for_line,
		pixel_ratio                  = 1,
	}
	m.zones.allocator = allocator
	m.color_to_id.allocator = allocator
	m.id_to_color.allocator = allocator
	append(&m.id_to_color, "")
}

overview_zone_manager_destroy :: proc(m: ^Overview_Zone_Manager) {
	allocator := m.zones.allocator
	for color in m.color_to_id do delete(color, allocator)
	delete(m.color_to_id)
	delete(m.id_to_color)
	delete(m.zones)
	m^ = {}
}

// Indexed by color id; [0] is "". Borrowed until the next resolve.
overview_zone_manager_get_id2color :: proc(m: ^Overview_Zone_Manager) -> []string {return m.id_to_color[:]}

// Copies the zones and their colors.
overview_zone_manager_set_zones :: proc(m: ^Overview_Zone_Manager, new_zones: []Overview_Ruler_Zone) {
	clear(&m.zones)
	append(&m.zones, ..new_zones)
	for &zone in m.zones {
		key, _, just_inserted, _ := map_entry(&m.color_to_id, zone.color)
		if just_inserted do key^ = strings.clone(zone.color, m.zones.allocator)
		zone.color = key^
	}
	slice.stable_sort_by(m.zones[:], proc(a, b: Overview_Ruler_Zone) -> bool {return overview_ruler_zone_compare(a, b) < 0})
}

@(private = "file")
set_size :: proc(m: ^Overview_Zone_Manager, field: ^f64, value: f64) -> bool {
	if field^ == value do return false
	field^ = value
	m.color_zones_invalid = true
	return true
}

overview_zone_manager_set_line_height :: proc(m: ^Overview_Zone_Manager, line_height: f64) -> bool {
	return set_size(m, &m.line_height, line_height)
}

overview_zone_manager_set_pixel_ratio :: proc(m: ^Overview_Zone_Manager, pixel_ratio: f64) {
	m.pixel_ratio = pixel_ratio
	m.color_zones_invalid = true
}

overview_zone_manager_get_dom_width :: proc(m: ^Overview_Zone_Manager) -> f64 {return m.dom_width}
overview_zone_manager_get_canvas_width :: proc(m: ^Overview_Zone_Manager) -> f64 {return m.dom_width * m.pixel_ratio}
overview_zone_manager_set_dom_width :: proc(m: ^Overview_Zone_Manager, width: f64) -> bool {return set_size(m, &m.dom_width, width)}

overview_zone_manager_get_dom_height :: proc(m: ^Overview_Zone_Manager) -> f64 {return m.dom_height}
overview_zone_manager_get_canvas_height :: proc(m: ^Overview_Zone_Manager) -> f64 {return m.dom_height * m.pixel_ratio}
overview_zone_manager_set_dom_height :: proc(m: ^Overview_Zone_Manager, height: f64) -> bool {return set_size(m, &m.dom_height, height)}

overview_zone_manager_get_outer_height :: proc(m: ^Overview_Zone_Manager) -> f64 {return m.outer_height}
overview_zone_manager_set_outer_height :: proc(m: ^Overview_Zone_Manager, outer_height: f64) -> bool {
	return set_size(m, &m.outer_height, outer_height)
}

// Sorted by color id, then by position. Owned by the caller.
overview_zone_manager_resolve_color_zones :: proc(m: ^Overview_Zone_Manager, allocator := context.allocator) -> []Color_Zone {
	line_height := math.floor(m.line_height)
	total_height := int(math.floor(overview_zone_manager_get_canvas_height(m)))
	outer_height := math.floor(m.outer_height)
	height_ratio := outer_height > 0 ? f64(total_height) / outer_height : 0
	half_minimum_height := int(math.floor(MINIMUM_HEIGHT * m.pixel_ratio / 2))

	all := make([]Color_Zone, len(m.zones), allocator)
	for &zone, i in m.zones {
		if !m.color_zones_invalid {
			if color_zone, ok := zone.color_zone.?; ok {
				all[i] = color_zone
				continue
			}
		}

		offset1 := m.get_vertical_offset_for_line(m.data, zone.start_line_number)
		offset2 := offset1 + f64(zone.height_in_lines) * line_height
		if zone.height_in_lines == 0 do offset2 = m.get_vertical_offset_for_line(m.data, zone.end_line_number) + line_height

		y1 := int(math.floor(height_ratio * offset1))
		y2 := int(math.floor(height_ratio * offset2))
		center := math.floor_div(y1 + y2, 2)
		half_height := max(y2 - center, half_minimum_height)
		if center - half_height < 0 do center = half_height
		if center + half_height > total_height do center = total_height - half_height

		color_id := m.color_to_id[zone.color]
		if color_id == 0 {
			color_id = len(m.id_to_color)
			m.color_to_id[zone.color] = color_id
			append(&m.id_to_color, zone.color)
		}
		all[i] = {center - half_height, center + half_height, color_id}
		zone.color_zone = all[i]
	}
	m.color_zones_invalid = false
	slice.stable_sort_by(all, proc(a, b: Color_Zone) -> bool {return color_zone_compare(a, b) < 0})
	return all
}
