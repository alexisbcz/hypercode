// GLSL 3.30, the same drawing as shaders_darwin.odin line by line. Struct layouts mirror scene.odin: a quad is one set of instance
// attributes, the side tables are buffer textures. Clips and shapes hold integers beside floats, so they are read as integers: a small
// integer read as a float is a denormal number, which GPUs may turn into 0.
#+private
package gfx

VERTEX_SOURCE :: `#version 330 core
layout(location = 0) in vec4 a_rect;
layout(location = 1) in vec4 a_uv;
layout(location = 2) in vec4 a_color;
layout(location = 3) in uvec4 a_data; // kind clip xform extra

uniform samplerBuffer u_xforms;
uniform samplerBuffer u_extra;
uniform vec4 u_pass;  // origin, size
uniform float u_flip; // 1: row 0 is at the bottom (the window), -1: at the top (a layer)

out vec2 v_p;               // local units; (along, across) for lines
out vec2 v_uv;
flat out vec2 v_scale;      // device pixels per local unit, x and y
flat out vec4 v_rect;
flat out vec4 v_uv_rect;
flat out vec4 v_color;
flat out uvec4 v_data;

const uint SOLID = 0u, MASK = 2u, COLOR = 3u, LINE = 5u;

void main() {
	vec4 m = texelFetch(u_xforms, int(a_data.z) * 2);
	vec4 t4 = texelFetch(u_xforms, int(a_data.z) * 2 + 1);
	vec2 corner = vec2(gl_VertexID & 1, gl_VertexID >> 1);
	vec4 rect = a_rect;
	vec2 scale = max(t4.zw, vec2(1e-6));
	uint kind = a_data.x;
	vec2 p;
	if (kind == LINE) {
		vec4 e = texelFetch(u_extra, int(a_data.w));
		vec2 along = (rect.zw - rect.xy) / e.w;
		vec2 across = vec2(-along.y, along.x);
		float pad = 1.0 / sqrt(scale.x * scale.y);
		float s = mix(-pad - e.z, e.w + pad + e.z, corner.x);
		float t = mix(-e.z - pad, e.z + pad, corner.y);
		p = rect.xy + along * s + across * t;
		v_p = vec2(s, t);
	} else {
		// Room for the antialiased edge. Glyphs, masks and pixel-aligned solids need none.
		bool grow = kind != MASK && kind != COLOR && !(kind == SOLID && a_data.z == 0u);
		vec2 pad = grow ? 1.0 / scale : vec2(0.0);
		p = mix(rect.xy - pad, rect.xy + rect.zw + pad, corner);
		v_p = p;
	}
	vec2 unit = (p - rect.xy) / max(rect.zw, vec2(1e-6));
	v_uv = mix(a_uv.xy, a_uv.zw, unit);
	vec2 device_p = m.xy * p.x + m.zw * p.y + t4.xy - u_pass.xy;
	gl_Position = vec4(device_p.x / u_pass.z * 2.0 - 1.0, (1.0 - device_p.y / u_pass.w * 2.0) * u_flip, 0.0, 1.0);
	v_scale = scale;
	v_rect = a_rect;
	v_uv_rect = a_uv;
	v_color = a_color;
	v_data = a_data;
}
`

FRAGMENT_SOURCE :: `#version 330 core
in vec2 v_p;
in vec2 v_uv;
flat in vec2 v_scale;
flat in vec4 v_rect;
flat in vec4 v_uv_rect;
flat in vec4 v_color;
flat in uvec4 v_data;
out vec4 result;

uniform samplerBuffer u_extra;
uniform usamplerBuffer u_clips;
uniform usamplerBuffer u_shapes;
uniform sampler2DArray u_masks;
uniform sampler2DArray u_colors;
uniform sampler2D u_image;
uniform vec4 u_pass;
uniform float u_flip;

const uint SOLID = 0u, BOX = 1u, MASK = 2u, COLOR = 3u, SHADOW = 4u, LINE = 5u, IMAGE = 6u, GRADIENT = 7u;
const uint STYLE_SOLID = 0u, STYLE_DASHED = 1u, STYLE_DOTTED = 2u, STYLE_DOUBLE = 3u, STYLE_WAVY = 4u;
const uint LAYER_UV = 0x80000000u;
const float PI = 3.14159265358979;

vec4 extra(uint index) { return texelFetch(u_extra, int(index)); }
float saturate(float x) { return clamp(x, 0.0, 1.0); }
float nearest(float x) { return floor(x + 0.5); }
float coverage(float distance_px) { return saturate(0.5 - distance_px); }

// radii: top-left, top-right, bottom-right, bottom-left
float pick_radius(vec2 q, vec4 radii) {
	return q.x < 0.0 ? (q.y < 0.0 ? radii.x : radii.w) : (q.y < 0.0 ? radii.y : radii.z);
}

float sd_round(vec2 p, vec4 rect, vec4 radii) {
	vec2 half_size = rect.zw * 0.5;
	vec2 q = p - rect.xy - half_size;
	float r = pick_radius(q, radii);
	vec2 d = abs(q) - half_size + r;
	return min(max(d.x, d.y), 0.0) + length(max(d, vec2(0.0))) - r;
}

// Same with elliptic corners: the inner edge of a border whose sides differ.
float sd_inner(vec2 p, vec4 rect, vec4 rx, vec4 ry) {
	vec2 half_size = rect.zw * 0.5;
	vec2 q = p - rect.xy - half_size;
	vec2 r = vec2(pick_radius(q, rx), pick_radius(q, ry));
	vec2 d = abs(q) - half_size;
	vec2 k = d + r;
	if (r.x > 0.0 && r.y > 0.0 && k.x > 0.0 && k.y > 0.0) {
		if (abs(r.x - r.y) < 1e-4) return length(k) - r.x;
		vec2 n = k / r;
		float f = length(n), g = length(n / r);
		return g > 0.0 ? f * (f - 1.0) / g : max(d.x, d.y);
	}
	return max(d.x, d.y);
}

// Distance in local units to a dash or dot pattern. s runs along the stroke of length total, t is the offset from its center.
float dash_distance(float s, float t, float total, float width, float scale, uint style, bool closed) {
	bool thick = width * scale >= 3.0;
	bool dots = style == STYLE_DOTTED;
	float on = dots ? width : width * (thick ? 2.0 : 3.0);
	float off = dots ? width : width * (thick ? 1.0 : 2.0);
	float period, phase;
	if (closed) {
		period = total / max(1.0, nearest(total / (on + off)));
		phase = s;
	} else {
		if (total <= on) return max(abs(s - total * 0.5) - total * 0.5, abs(t) - width * 0.5);
		// Starts and ends with a full dash.
		period = (total - on) / max(1.0, nearest((total - on) / (on + off)));
		phase = s - on * 0.5;
	}
	float index = nearest(phase / period);
	if (!closed) index = clamp(index, 0.0, nearest((total - on) / period));
	float u = phase - index * period;
	if (dots && thick) return length(vec2(u, t)) - width * 0.5;
	return max(abs(u) - on * 0.5, abs(t) - width * 0.5);
}

// Position along the center line of a rounded border, clockwise from the end of the top-left corner.
vec2 perimeter(vec2 p, vec4 rect, vec4 radii, float inset) {
	vec4 r = max(radii - inset, vec4(0.0));
	float x0 = rect.x + inset, y0 = rect.y + inset, x1 = rect.x + rect.z - inset, y1 = rect.y + rect.w - inset;
	const float q = PI / 2.0;
	float top = max(x1 - x0 - r.x - r.y, 0.0), right = max(y1 - y0 - r.y - r.z, 0.0);
	float bottom = max(x1 - x0 - r.z - r.w, 0.0), left = max(y1 - y0 - r.w - r.x, 0.0);
	float s1 = top, s2 = s1 + q * r.y, s3 = s2 + right, s4 = s3 + q * r.z, s5 = s4 + bottom, s6 = s5 + q * r.w, s7 = s6 + left;
	float total = s7 + q * r.x;
	float s;
	vec2 a = vec2(x1 - r.y, y0 + r.y), b = vec2(x1 - r.z, y1 - r.z), c = vec2(x0 + r.w, y1 - r.w), d = vec2(x0 + r.x, y0 + r.x);
	if (p.x > a.x && p.y < a.y) s = s1 + atan(p.x - a.x, a.y - p.y) * r.y;
	else if (p.x > b.x && p.y > b.y) s = s3 + atan(p.y - b.y, p.x - b.x) * r.z;
	else if (p.x < c.x && p.y > c.y) s = s5 + atan(c.x - p.x, p.y - c.y) * r.w;
	else if (p.x < d.x && p.y < d.y) s = s7 + atan(d.y - p.y, d.x - p.x) * r.x;
	else {
		float dt = p.y - y0, dr = x1 - p.x, db = y1 - p.y, dl = p.x - x0;
		float m = min(min(dt, db), min(dl, dr));
		if (m == dt) s = p.x - d.x;
		else if (m == dr) s = s2 + p.y - a.y;
		else if (m == db) s = s4 + b.x - p.x;
		else s = s6 + c.y - p.y;
	}
	return vec2(s, total);
}

vec4 premultiply(vec4 c) { return vec4(c.rgb * c.a, c.a); }

vec4 shade_box(vec2 p, vec2 scale2, vec4 rect, vec4 fill_color, uint e) {
	float scale = sqrt(scale2.x * scale2.y);
	vec4 radii = extra(e);
	vec4 widths = extra(e + 1u); // top right bottom left
	uint style = uint(extra(e + 6u).x);
	float outer = sd_round(p, rect, radii);
	float shape = coverage(outer * scale);
	vec4 fill = premultiply(fill_color);
	if (shape <= 0.0 || widths == vec4(0.0)) return fill * shape;

	bool rounded = any(greaterThan(radii, vec4(0.0)));
	// A side without border must not leave a fringe at a fractional edge.
	vec4 w = rounded ? widths : mix(widths, vec4(-1.0 / scale), lessThanEqual(widths, vec4(0.0)));
	vec4 inner_rect = vec4(rect.x + w.w, rect.y + w.x, rect.z - w.w - w.y, rect.w - w.x - w.z);
	float inside = 0.0;
	if (inner_rect.z > 0.0 && inner_rect.w > 0.0) {
		vec4 rx = max(radii - vec4(widths.w, widths.y, widths.y, widths.w), vec4(0.0));
		vec4 ry = max(radii - vec4(widths.x, widths.x, widths.z, widths.z), vec4(0.0));
		inside = coverage(sd_inner(p, inner_rect, rx, ry) * scale);
	}
	float band = 1.0 - inside;
	if (band <= 0.0) return fill * shape;

	// The side that owns this point: smallest depth relative to its width, which also gives the mitre in the corners.
	vec4 depth = vec4(p.y - rect.y, rect.x + rect.z - p.x, rect.y + rect.w - p.y, p.x - rect.x);
	vec4 rel = mix(depth / max(widths, vec4(1e-6)), vec4(1e9), lessThanEqual(widths, vec4(0.0)));
	int first = 0;
	for (int i = 1; i < 4; i++) if (rel[i] < rel[first]) first = i;
	int second = -1;
	for (int i = 0; i < 4; i++) if (i != first && widths[i] > 0.0 && (second < 0 || rel[i] < rel[second])) second = i;
	vec4 color = premultiply(extra(e + 2u + uint(first)));
	if (second >= 0) {
		vec4 other = premultiply(extra(e + 2u + uint(second)));
		if (other != color) {
			float slope = length(vec2(1.0 / widths[first], 1.0 / widths[second]));
			color = mix(other, color, saturate(0.5 + (rel[second] - rel[first]) / slope * scale));
		}
	}

	if (style == STYLE_DASHED || style == STYLE_DOTTED) {
		float width = widths[first];
		float d;
		if (rounded) {
			vec2 s = perimeter(p, rect, radii, width * 0.5);
			d = dash_distance(s.x, -outer - width * 0.5, s.y, width, scale, style, true);
		} else {
			bool horizontal = first == 0 || first == 2;
			float s = horizontal ? p.x - rect.x : p.y - rect.y;
			d = dash_distance(s, depth[first] - width * 0.5, horizontal ? rect.z : rect.w, width, scale, style, false);
		}
		band *= coverage(d * scale);
	} else if (style == STYLE_DOUBLE) {
		float width = widths[first];
		if (width * scale >= 3.0) {
			float line = max(1.0, nearest(width * scale / 3.0)) / scale;
			float across = rounded ? -outer : depth[first];
			float gap = max(line - across, across - (width - line)); // negative inside the gap
			band *= saturate(0.5 + gap * scale);
		}
	}
	vec4 border = color * band;
	return (border + fill * (1.0 - border.a)) * shape;
}

// Gaussian-blurred rounded rectangle: exact along x, sampled along y.
vec2 erf2(vec2 v) {
	vec2 s = sign(v), a = abs(v);
	vec2 x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
	x *= x;
	return s - s / (x * x);
}
float shadow_row(float x, float y, float sigma, float corner, vec2 half_size) {
	float delta = min(half_size.y - corner - abs(y), 0.0);
	float curved = half_size.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
	vec2 integral = 0.5 + 0.5 * erf2((x + vec2(-curved, curved)) * (sqrt(0.5) / sigma));
	return integral.y - integral.x;
}
float blurred_box(vec2 at, vec4 rect, vec4 radii, float sigma, float scale) {
	if (sigma * scale < 0.25) return coverage(sd_round(at, rect, radii) * scale);
	vec2 half_size = rect.zw * 0.5;
	vec2 p = at - rect.xy - half_size;
	float corner = pick_radius(p, radii);
	float low = p.y - half_size.y, high = p.y + half_size.y;
	float start = clamp(-3.0 * sigma, low, high), end = clamp(3.0 * sigma, low, high);
	const int samples = 6;
	float width = (end - start) / float(samples);
	float y = start + width * 0.5;
	float value = 0.0;
	for (int i = 0; i < samples; i++) {
		value += shadow_row(p.x, p.y - y, sigma, corner, half_size) * exp(-(y * y) / (2.0 * sigma * sigma)) / (sqrt(2.0 * PI) * sigma) * width;
		y += width;
	}
	return saturate(value);
}

float shade_shadow(vec2 p, vec2 scale2, uint e) {
	float scale = sqrt(scale2.x * scale2.y);
	vec4 last = extra(e + 4u);
	float shadow = blurred_box(p, extra(e), extra(e + 1u), last.x, scale);
	float box = coverage(sd_round(p, extra(e + 2u), extra(e + 3u)) * scale);
	return last.y > 0.0 ? (1.0 - shadow) * box : shadow * (1.0 - box);
}

float shade_line(vec2 p, vec2 scale2, vec4 e) {
	float scale = sqrt(scale2.x * scale2.y);
	float width = e.x, total = e.w;
	uint style = uint(e.y);
	float ends = max(-p.x, p.x - total);
	if (style == STYLE_DASHED || style == STYLE_DOTTED) return coverage(dash_distance(p.x, p.y, total, width, scale, style, false) * scale);
	if (style == STYLE_DOUBLE) return coverage(max(abs(abs(p.y) - width) - width * 0.5, ends) * scale);
	if (style == STYLE_WAVY) {
		// One wave is 6 units long for a 1 unit stroke, like the squiggles of VS Code.
		float k = 2.0 * PI / (4.0 * width + 2.0);
		float wave = -width * sin(k * p.x);
		float slope = width * k * cos(k * p.x);
		float d = abs(p.y - wave) / sqrt(1.0 + slope * slope) - width * 0.5;
		return coverage(max(d, ends) * scale);
	}
	return coverage(max(abs(p.y) - width * 0.5, ends) * scale);
}

vec4 shade_gradient(vec2 p, uint e) {
	vec4 line = extra(e + 1u);
	vec2 axis = line.zw - line.xy;
	float t = dot(p - line.xy, axis) / dot(axis, axis);
	uint count = uint(extra(e + 2u).x);
	uint stops = e + 3u; // premultiplied color, then offset
	if (t <= extra(stops + 1u).x) return extra(stops);
	for (uint i = 1u; i < count; i++) {
		float offset = extra(stops + i * 2u + 1u).x;
		if (t < offset) {
			float before = extra(stops + i * 2u - 1u).x;
			return mix(extra(stops + i * 2u - 2u), extra(stops + i * 2u), (t - before) / (offset - before));
		}
	}
	return extra(stops + (count - 1u) * 2u);
}

vec4 shape_part(uint index, int part) { return uintBitsToFloat(texelFetch(u_shapes, int(index) * 5 + part)); }

float clip_coverage(vec2 px, uint index) {
	vec4 bounds = uintBitsToFloat(texelFetch(u_clips, int(index) * 2));
	uint i = texelFetch(u_clips, int(index) * 2 + 1).x;
	vec2 edge = clamp(min(px - bounds.xy, bounds.zw - px) + 0.5, 0.0, 1.0);
	float value = edge.x * edge.y;
	while (i != 0u && value > 0.0) {
		vec4 inv = shape_part(i, 0), inv_t = shape_part(i, 1);
		vec2 p = inv.xy * px.x + inv.zw * px.y + inv_t.xy;
		value *= coverage(sd_round(p, shape_part(i, 2), shape_part(i, 3)) * inv_t.z);
		i = texelFetch(u_shapes, int(i) * 5 + 4).x;
	}
	return value;
}

void main() {
	uint kind = v_data.x, e = v_data.w;
	vec2 pixel = vec2(gl_FragCoord.x, u_flip > 0.0 ? u_pass.w - gl_FragCoord.y : gl_FragCoord.y);
	float cover = clip_coverage(pixel + u_pass.xy, v_data.y);
	result = vec4(0.0);
	if (cover <= 0.0) return;
	vec4 color = v_color;
	if (kind == MASK) {
		vec2 texel = 0.5 / vec2(textureSize(u_masks, 0).xy);
		vec2 at = clamp(v_uv, v_uv_rect.xy + texel, v_uv_rect.zw - texel);
		result = premultiply(color) * (cover * textureLod(u_masks, vec3(at, float(e)), 0.0).r);
	} else if (kind == SOLID) {
		// Box filter: also right for rectangles thinner than a pixel.
		vec2 a = (v_p - v_rect.xy) * v_scale, b = (v_rect.xy + v_rect.zw - v_p) * v_scale;
		vec2 c = max(min(b, vec2(0.5)) + min(a, vec2(0.5)), vec2(0.0));
		result = premultiply(color) * (cover * c.x * c.y);
	} else if (kind == BOX) {
		result = shade_box(v_p, v_scale, v_rect, color, e) * cover;
	} else if (kind == COLOR) {
		vec2 texel = 0.5 / vec2(textureSize(u_colors, 0).xy);
		vec2 at = clamp(v_uv, v_uv_rect.xy + texel, v_uv_rect.zw - texel);
		result = textureLod(u_colors, vec3(at, float(e)), 0.0) * (cover * color.a);
	} else if (kind == SHADOW) {
		result = premultiply(color) * (cover * shade_shadow(v_p, v_scale, e));
	} else if (kind == LINE) {
		result = premultiply(color) * (cover * shade_line(v_p, v_scale, extra(e)));
	} else if (kind == IMAGE) {
		bool layer = (e & LAYER_UV) != 0u;
		vec2 size = vec2(textureSize(u_image, 0));
		vec2 at = layer ? v_uv / size : v_uv;
		// Explicit gradients: derivatives are undefined after the early return above.
		vec2 unit = abs(v_uv_rect.zw - v_uv_rect.xy) / max(v_rect.zw * v_scale, vec2(1e-6));
		float lod = layer ? 0.0 : log2(max(max(unit.x * size.x, unit.y * size.y), 1.0));
		vec4 texel = textureLod(u_image, at, lod);
		float shape = coverage(sd_round(v_p, v_rect, extra(e & ~LAYER_UV)) * sqrt(v_scale.x * v_scale.y));
		result = texel * vec4(color.rgb * color.a, color.a) * (cover * shape);
	} else if (kind == GRADIENT) {
		float shape = coverage(sd_round(v_p, v_rect, extra(e)) * sqrt(v_scale.x * v_scale.y));
		result = shade_gradient(v_p, e) * (cover * shape * color.a);
	}
}
`
