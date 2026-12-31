// Ported from vscode/src/vs/workbench/contrib/scm/browser/scmHistory.ts (MIT)
// The lanes of the commit graph. Every row knows the lanes that come in at its top and the ones that leave at its bottom; a lane waits
// for one commit.
package wb_scm

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strings"
import "hc:dom"
import "hc:gfx"
import "hc:platform"

@(private)
LANE_WIDTH :: 11
@(private = "file")
LANE_HEIGHT :: 22
@(private = "file")
CURVE :: 5

@(private)
Graph_Lane :: struct {
	id:    string, // of the commit that the lane leads to
	color: string, // id of a color
}

@(private)
Commit_Row :: struct {
	using commit:  Commit,
	path:          string, // of the file at this commit, in the history of a file
	input, output: []Graph_Lane,
	is_head:       bool,
}

// What colors the lanes of the branches that matter.
@(private)
Graph_Heads :: struct {
	head:     string, // the checked out commit
	branch:   string, // "refs/heads/main"
	upstream: string, // "refs/remotes/origin/main"
	next:     int, // the next color of the others
}

// The names of a commit: "HEAD -> refs/heads/main, tag: refs/tags/v1".
@(private)
split_names :: proc(refs: string, allocator := context.temp_allocator) -> []string {
	list := make([dynamic]string, allocator)
	rest := refs
	for name in strings.split_iterator(&rest, ", ") {
		n := strings.trim_prefix(strings.trim_prefix(name, "HEAD -> "), "tag: ")
		if n != "" && n != "HEAD" && !strings.has_suffix(n, "/HEAD") do append(&list, n)
	}
	return list[:]
}

@(private = "file")
name_color :: proc(refs: string, heads: ^Graph_Heads) -> string {
	color := ""
	for name in split_names(refs) {
		if heads.branch != "" && name == heads.branch do return GRAPH_REF
		if heads.upstream != "" && name == heads.upstream do color = GRAPH_REMOTE_REF
	}
	return color
}

// Continues after `before`, the last row above, or nil.
@(private)
graph_layout :: proc(rows: []Commit_Row, before: ^Commit_Row, heads: ^Graph_Heads, allocator: runtime.Allocator) {
	COLORS := [?]string{GRAPH_LANE_1, GRAPH_LANE_2, GRAPH_LANE_3, GRAPH_LANE_4, GRAPH_LANE_5}
	by_oid := make(map[string]int, context.temp_allocator)
	for row, i in rows do by_oid[row.oid] = i
	lanes := before.output if before != nil else nil
	for &row in rows {
		row.is_head = row.oid == heads.head
		row.input = lanes
		out := make([dynamic]Graph_Lane, 0, len(lanes) + len(row.parents), allocator)
		has_first := false
		if len(row.parents) > 0 do for lane in lanes {
			if lane.id != row.oid {
				append(&out, lane)
				continue
			}
			if has_first do continue
			color := name_color(row.refs, heads)
			append(&out, Graph_Lane{row.parents[0], color if color != "" else lane.color})
			has_first = true
		}
		else do for lane in lanes do if lane.id != row.oid do append(&out, lane)
		for i in (1 if has_first else 0) ..< len(row.parents) {
			color := ""
			if i == 0 do color = name_color(row.refs, heads)
			else {
				for lane in out do if lane.id == row.parents[i] {
					color = lane.color
					break
				}
				if parent, known := by_oid[row.parents[i]]; color == "" && known do color = name_color(rows[parent].refs, heads)
			}
			if color == "" {
				color = COLORS[heads.next %% len(COLORS)]
				heads.next += 1
			}
			append(&out, Graph_Lane{row.parents[i], color})
		}
		row.output = out[:]
		lanes = row.output
	}
}

@(private)
graph_width :: proc(row: ^Commit_Row) -> f64 {return LANE_WIDTH * f64(max(len(row.input), len(row.output), 1) + 1)}

@(private = "file")
circle_lane :: proc(row: ^Commit_Row) -> (index: int, color: string) {
	index = len(row.input)
	for lane, i in row.input do if lane.id == row.oid {
		index = i
		break
	}
	switch {
	case index < len(row.output): color = row.output[index].color
	case index < len(row.input): color = row.input[index].color
	case: color = GRAPH_REF
	}
	return
}

@(private)
theme_color :: proc(theme: ^platform.Color_Theme, id: string) -> gfx.Color {
	c, ok := platform.color_theme_get_color(theme, id).?
	if !ok do return {0.5, 0.5, 0.5, 1}
	return {f32(c.rgba.r) / 255, f32(c.rgba.g) / 255, f32(c.rgba.b) / 255, f32(c.rgba.a)}
}

@(private)
graph_paint :: proc(row: ^Commit_Row, theme: ^platform.Color_Theme, background: string, c: ^dom.Canvas_Context) {
	Pen :: struct {
		c:     ^dom.Canvas_Context,
		color: gfx.Color,
	}
	line :: proc(p: Pen, x1, y1, x2, y2: f32) {
		append(p.c.out, gfx.Cmd_Line{from = {p.c.x + x1, p.c.y + y1}, to = {p.c.x + x2, p.c.y + y2}, width = 1, color = p.color, style = .Solid})
	}
	// A quarter or so of a circle, angles in quarters
	arc :: proc(p: Pen, x, y, radius, from, to: f32) {
		STEPS :: 6
		at := [2]f32{x + radius * math.cos(from * math.PI / 2), y + radius * math.sin(from * math.PI / 2)}
		for i in 1 ..= STEPS {
			angle := (from + (to - from) * f32(i) / STEPS) * math.PI / 2
			next := [2]f32{x + radius * math.cos(angle), y + radius * math.sin(angle)}
			line(p, at.x, at.y, next.x, next.y)
			at = next
		}
	}
	center :: proc(lane: int) -> f32 {return f32(LANE_WIDTH * (lane + 1))}
	MIDDLE :: f32(LANE_HEIGHT) / 2
	at, color := circle_lane(row)

	leaving := 0
	for lane, i in row.input {
		p := Pen{c, theme_color(theme, lane.color)}
		x := center(i)
		if lane.id == row.oid {
			if i != at {
				// Bends to the commit
				arc(p, x - LANE_WIDTH, 0, LANE_WIDTH, 0, 1)
				line(p, x - LANE_WIDTH, LANE_WIDTH, center(at), LANE_WIDTH)
			} else if len(row.parents) > 0 do leaving += 1
			continue
		}
		if leaving >= len(row.output) || row.output[leaving].id != lane.id do continue
		if i == leaving {
			line(p, x, 0, x, LANE_HEIGHT)
		} else {
			to := center(leaving)
			line(p, x, 0, x, 6)
			arc(p, x - CURVE, 6, CURVE, 0, 1)
			line(p, x - CURVE, MIDDLE, to + CURVE, MIDDLE)
			arc(p, to + CURVE, MIDDLE + CURVE, CURVE, 3, 2)
			line(p, to, MIDDLE + CURVE, to, LANE_HEIGHT)
		}
		leaving += 1
	}
	for parent, i in row.parents {
		if i == 0 do continue
		to := -1
		#reverse for lane, k in row.output do if lane.id == parent {
			to = k
			break
		}
		if to < 0 do continue
		p := Pen{c, theme_color(theme, row.output[to].color)}
		x := f32(LANE_WIDTH * to)
		arc(p, x, MIDDLE + LANE_WIDTH, LANE_WIDTH, 3, 4)
		line(p, x, MIDDLE, center(at), MIDDLE)
	}
	has_input := at < len(row.input) && row.input[at].id == row.oid
	if has_input do line({c, theme_color(theme, row.input[at].color)}, center(at), 0, center(at), MIDDLE)
	own := theme_color(theme, color)
	if len(row.parents) > 0 do line({c, own}, center(at), MIDDLE, center(at), LANE_HEIGHT)

	dot :: proc(c: ^dom.Canvas_Context, x, radius, border: f32, fill, stroke: gfx.Color) {
		append(c.out, gfx.Cmd_Rect{
			rect = {c.x + x - radius, c.y + MIDDLE - radius, 2 * radius, 2 * radius},
			radii = {radius, radius, radius, radius},
			fill = fill,
			border_widths = {border, border, border, border},
			border_colors = {stroke, stroke, stroke, stroke},
		})
	}
	behind := theme_color(theme, background)
	x := center(at)
	switch {
	case row.is_head:
		dot(c, x, 6, 2, behind, own)
		dot(c, x, 2, 0, own, own)
	case len(row.parents) > 1:
		dot(c, x, 5, 1, behind, own)
		dot(c, x, 3, 0, own, own)
	case: dot(c, x, 4, 0, own, own)
	}
}
