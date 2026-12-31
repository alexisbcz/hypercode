// Metal shading language source, compiled at start-up. Struct layouts mirror scene.odin.
#+private
package gfx

SHADER_SOURCE :: `
#include <metal_stdlib>
using namespace metal;

struct Quad { packed_float4 rect, uv, color; uint kind, clip, xform, extra; };
struct Xform { float4 m, t; };
struct Clip { float4 bounds; uint4 shape; };
struct Shape { float4 inv, inv_t, rect, radii; uint4 next; };
struct Pass { float2 origin, size; };

enum { SOLID, BOX, MASK, COLOR, SHADOW, LINE, IMAGE, GRADIENT };
enum { STYLE_SOLID, STYLE_DASHED, STYLE_DOTTED, STYLE_DOUBLE, STYLE_WAVY };
constant uint LAYER_UV = 0x80000000u;

struct Varying {
	float4 position [[position]];
	float2 p;               // local units; (along, across) for lines
	float2 uv;
	float2 scale [[flat]];  // device pixels per local unit, x and y
	uint quad [[flat]];
};

vertex Varying quad_vertex(uint vertex_id [[vertex_id]], uint instance [[instance_id]],
	const device Quad *quads [[buffer(0)]], constant Pass &pass [[buffer(1)]],
	const device Xform *xforms [[buffer(2)]], const device float4 *extra [[buffer(3)]])
{
	const device Quad &q = quads[instance];
	const device Xform &x = xforms[q.xform];
	float2 corner = float2(vertex_id & 1, vertex_id >> 1);
	float4 rect = q.rect;
	float2 scale = max(x.t.zw, 1e-6);
	Varying out;
	float2 p;
	if (q.kind == LINE) {
		float4 e = extra[q.extra];
		float2 along = (rect.zw - rect.xy) / e.w;
		float2 across = float2(-along.y, along.x);
		float pad = 1 / sqrt(scale.x * scale.y);
		float s = mix(-pad - e.z, e.w + pad + e.z, corner.x);
		float t = mix(-e.z - pad, e.z + pad, corner.y);
		p = rect.xy + along * s + across * t;
		out.p = float2(s, t);
	} else {
		// Room for the antialiased edge. Glyphs, masks and pixel-aligned solids need none.
		bool grow = q.kind != MASK && q.kind != COLOR && !(q.kind == SOLID && q.xform == 0);
		float2 pad = grow ? 1 / scale : float2(0);
		p = mix(rect.xy - pad, rect.xy + rect.zw + pad, corner);
		out.p = p;
	}
	float2 unit = (p - rect.xy) / max(rect.zw, 1e-6);
	out.uv = mix(float2(q.uv[0], q.uv[1]), float2(q.uv[2], q.uv[3]), unit);
	float2 device_p = x.m.xy * p.x + x.m.zw * p.y + x.t.xy - pass.origin;
	out.position = float4(device_p.x / pass.size.x * 2 - 1, 1 - device_p.y / pass.size.y * 2, 0, 1);
	out.scale = scale;
	out.quad = instance;
	return out;
}

static float coverage(float distance_px) { return saturate(0.5 - distance_px); }

// radii: top-left, top-right, bottom-right, bottom-left
static float pick_radius(float2 q, float4 radii) {
	return q.x < 0 ? (q.y < 0 ? radii.x : radii.w) : (q.y < 0 ? radii.y : radii.z);
}

static float sd_round(float2 p, float4 rect, float4 radii) {
	float2 half_size = rect.zw * 0.5;
	float2 q = p - rect.xy - half_size;
	float r = pick_radius(q, radii);
	float2 d = abs(q) - half_size + r;
	return min(max(d.x, d.y), 0.0) + length(max(d, 0.0)) - r;
}

// Same with elliptic corners: the inner edge of a border whose sides differ.
static float sd_inner(float2 p, float4 rect, float4 rx, float4 ry) {
	float2 half_size = rect.zw * 0.5;
	float2 q = p - rect.xy - half_size;
	float2 r = float2(pick_radius(q, rx), pick_radius(q, ry));
	float2 d = abs(q) - half_size;
	float2 k = d + r;
	if (r.x > 0 && r.y > 0 && k.x > 0 && k.y > 0) {
		if (abs(r.x - r.y) < 1e-4) return length(k) - r.x;
		float2 n = k / r;
		float f = length(n), g = length(n / r);
		return g > 0 ? f * (f - 1) / g : max(d.x, d.y);
	}
	return max(d.x, d.y);
}

// Distance in local units to a dash or dot pattern. s runs along the stroke of length total, t is the offset from its center.
static float dash_distance(float s, float t, float total, float width, float scale, uint style, bool closed) {
	bool thick = width * scale >= 3;
	bool dots = style == STYLE_DOTTED;
	float on = dots ? width : width * (thick ? 2 : 3);
	float off = dots ? width : width * (thick ? 1 : 2);
	float period, phase;
	if (closed) {
		period = total / max(1.0, round(total / (on + off)));
		phase = s;
	} else {
		if (total <= on) return max(abs(s - total * 0.5) - total * 0.5, abs(t) - width * 0.5);
		// Starts and ends with a full dash.
		period = (total - on) / max(1.0, round((total - on) / (on + off)));
		phase = s - on * 0.5;
	}
	float index = round(phase / period);
	if (!closed) index = clamp(index, 0.0, round((total - on) / period));
	float u = phase - index * period;
	if (dots && thick) return length(float2(u, t)) - width * 0.5;
	return max(abs(u) - on * 0.5, abs(t) - width * 0.5);
}

// Position along the center line of a rounded border, clockwise from the end of the top-left corner.
static float2 perimeter(float2 p, float4 rect, float4 radii, float inset) {
	float4 r = max(radii - inset, 0.0);
	float x0 = rect.x + inset, y0 = rect.y + inset, x1 = rect.x + rect.z - inset, y1 = rect.y + rect.w - inset;
	const float q = M_PI_2_F;
	float top = max(x1 - x0 - r.x - r.y, 0.0), right = max(y1 - y0 - r.y - r.z, 0.0);
	float bottom = max(x1 - x0 - r.z - r.w, 0.0), left = max(y1 - y0 - r.w - r.x, 0.0);
	float s1 = top, s2 = s1 + q * r.y, s3 = s2 + right, s4 = s3 + q * r.z, s5 = s4 + bottom, s6 = s5 + q * r.w, s7 = s6 + left;
	float total = s7 + q * r.x;
	float s;
	float2 a = float2(x1 - r.y, y0 + r.y), b = float2(x1 - r.z, y1 - r.z), c = float2(x0 + r.w, y1 - r.w), d = float2(x0 + r.x, y0 + r.x);
	if (p.x > a.x && p.y < a.y) s = s1 + atan2(p.x - a.x, a.y - p.y) * r.y;
	else if (p.x > b.x && p.y > b.y) s = s3 + atan2(p.y - b.y, p.x - b.x) * r.z;
	else if (p.x < c.x && p.y > c.y) s = s5 + atan2(c.x - p.x, p.y - c.y) * r.w;
	else if (p.x < d.x && p.y < d.y) s = s7 + atan2(d.y - p.y, d.x - p.x) * r.x;
	else {
		float dt = p.y - y0, dr = x1 - p.x, db = y1 - p.y, dl = p.x - x0;
		float m = min(min(dt, db), min(dl, dr));
		if (m == dt) s = p.x - d.x;
		else if (m == dr) s = s2 + p.y - a.y;
		else if (m == db) s = s4 + b.x - p.x;
		else s = s6 + c.y - p.y;
	}
	return float2(s, total);
}

static float4 premultiply(float4 c) { return float4(c.rgb * c.a, c.a); }

static float4 shade_box(float2 p, float2 scale2, const device Quad &q, const device float4 *e) {
	float scale = sqrt(scale2.x * scale2.y);
	float4 rect = q.rect;
	float4 radii = e[0];
	float4 widths = e[1]; // top right bottom left
	uint style = uint(e[6].x);
	float outer = sd_round(p, rect, radii);
	float shape = coverage(outer * scale);
	float4 fill = premultiply(float4(q.color));
	if (shape <= 0 || all(widths == 0)) return fill * shape;

	bool rounded = any(radii > 0);
	// A side without border must not leave a fringe at a fractional edge.
	float4 w = rounded ? widths : select(widths, float4(-1 / scale), widths <= 0);
	float4 inner_rect = float4(rect.x + w.w, rect.y + w.x, rect.z - w.w - w.y, rect.w - w.x - w.z);
	float inside = 0;
	if (inner_rect.z > 0 && inner_rect.w > 0) {
		float4 rx = max(radii - float4(widths.w, widths.y, widths.y, widths.w), 0.0);
		float4 ry = max(radii - float4(widths.x, widths.x, widths.z, widths.z), 0.0);
		inside = coverage(sd_inner(p, inner_rect, rx, ry) * scale);
	}
	float band = 1 - inside;
	if (band <= 0) return fill * shape;

	// The side that owns this point: smallest depth relative to its width, which also gives the mitre in the corners.
	float4 depth = float4(p.y - rect.y, rect.x + rect.z - p.x, rect.y + rect.w - p.y, p.x - rect.x);
	float4 rel = select(depth / max(widths, 1e-6), float4(1e9), widths <= 0);
	int first = 0;
	for (int i = 1; i < 4; i++) if (rel[i] < rel[first]) first = i;
	int second = -1;
	for (int i = 0; i < 4; i++) if (i != first && widths[i] > 0 && (second < 0 || rel[i] < rel[second])) second = i;
	float4 color = premultiply(e[2 + first]);
	if (second >= 0) {
		float4 other = premultiply(e[2 + second]);
		if (any(other != color)) {
			float slope = length(float2(1 / widths[first], 1 / widths[second]));
			color = mix(other, color, saturate(0.5 + (rel[second] - rel[first]) / slope * scale));
		}
	}

	if (style == STYLE_DASHED || style == STYLE_DOTTED) {
		float width = widths[first];
		float d;
		if (rounded) {
			float2 s = perimeter(p, rect, radii, width * 0.5);
			d = dash_distance(s.x, -outer - width * 0.5, s.y, width, scale, style, true);
		} else {
			bool horizontal = first == 0 || first == 2;
			float s = horizontal ? p.x - rect.x : p.y - rect.y;
			d = dash_distance(s, depth[first] - width * 0.5, horizontal ? rect.z : rect.w, width, scale, style, false);
		}
		band *= coverage(d * scale);
	} else if (style == STYLE_DOUBLE) {
		float width = widths[first];
		if (width * scale >= 3) {
			float line = max(1.0, round(width * scale / 3)) / scale;
			float across = (rounded ? -outer : depth[first]);
			float gap = max(line - across, across - (width - line)); // negative inside the gap
			band *= saturate(0.5 + gap * scale);
		}
	}
	float4 border = color * band;
	return (border + fill * (1 - border.a)) * shape;
}

// Gaussian-blurred rounded rectangle: exact along x, sampled along y.
static float2 erf2(float2 x) {
	float2 s = sign(x), a = abs(x);
	x = 1 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
	x *= x;
	return s - s / (x * x);
}
static float shadow_row(float x, float y, float sigma, float corner, float2 half_size) {
	float delta = min(half_size.y - corner - abs(y), 0.0);
	float curved = half_size.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
	float2 integral = 0.5 + 0.5 * erf2((x + float2(-curved, curved)) * (sqrt(0.5) / sigma));
	return integral.y - integral.x;
}
static float blurred_box(float2 p, float4 rect, float4 radii, float sigma, float scale) {
	if (sigma * scale < 0.25) return coverage(sd_round(p, rect, radii) * scale);
	float2 half_size = rect.zw * 0.5;
	p -= rect.xy + half_size;
	float corner = pick_radius(p, radii);
	float low = p.y - half_size.y, high = p.y + half_size.y;
	float start = clamp(-3 * sigma, low, high), end = clamp(3 * sigma, low, high);
	const int samples = 6;
	float step = (end - start) / samples;
	float y = start + step * 0.5;
	float value = 0;
	for (int i = 0; i < samples; i++) {
		value += shadow_row(p.x, p.y - y, sigma, corner, half_size) * exp(-(y * y) / (2 * sigma * sigma)) / (sqrt(2 * M_PI_F) * sigma) * step;
		y += step;
	}
	return saturate(value);
}

static float shade_shadow(float2 p, float2 scale2, const device float4 *e) {
	float scale = sqrt(scale2.x * scale2.y);
	float shadow = blurred_box(p, e[0], e[1], e[4].x, scale);
	float box = coverage(sd_round(p, e[2], e[3]) * scale);
	return e[4].y > 0 ? (1 - shadow) * box : shadow * (1 - box);
}

static float shade_line(float2 p, float2 scale2, float4 e) {
	float scale = sqrt(scale2.x * scale2.y);
	float width = e.x, total = e.w;
	uint style = uint(e.y);
	float ends = max(-p.x, p.x - total);
	switch (style) {
	case STYLE_DASHED:
	case STYLE_DOTTED:
		return coverage(dash_distance(p.x, p.y, total, width, scale, style, false) * scale);
	case STYLE_DOUBLE:
		return coverage(max(abs(abs(p.y) - width) - width * 0.5, ends) * scale);
	case STYLE_WAVY: {
		// One wave is 6 units long for a 1 unit stroke, like the squiggles of VS Code.
		float k = 2 * M_PI_F / (4 * width + 2);
		float wave = -width * sin(k * p.x);
		float slope = width * k * cos(k * p.x);
		float d = abs(p.y - wave) / sqrt(1 + slope * slope) - width * 0.5;
		return coverage(max(d, ends) * scale);
	}
	default:
		return coverage(max(abs(p.y) - width * 0.5, ends) * scale);
	}
}

static float4 shade_gradient(float2 p, const device float4 *e) {
	float2 from = e[1].xy, axis = e[1].zw - from;
	float t = dot(p - from, axis) / dot(axis, axis);
	int count = int(e[2].x);
	const device float4 *stops = e + 3; // premultiplied color, then offset
	if (t <= stops[1].x) return stops[0];
	for (int i = 1; i < count; i++) {
		float offset = stops[i * 2 + 1].x;
		if (t < offset) {
			float before = stops[i * 2 - 1].x;
			return mix(stops[i * 2 - 2], stops[i * 2], (t - before) / (offset - before));
		}
	}
	return stops[(count - 1) * 2];
}

static float clip_coverage(float2 px, uint index, const device Clip *clips, const device Shape *shapes) {
	const device Clip &clip = clips[index];
	float2 edge = saturate(min(px - clip.bounds.xy, clip.bounds.zw - px) + 0.5);
	float value = edge.x * edge.y;
	for (uint i = clip.shape.x; i != 0 && value > 0; i = shapes[i].next.x) {
		const device Shape &s = shapes[i];
		float2 p = s.inv.xy * px.x + s.inv.zw * px.y + s.inv_t.xy;
		value *= coverage(sd_round(p, s.rect, s.radii) * s.inv_t.z);
	}
	return value;
}

fragment float4 quad_fragment(Varying in [[stage_in]],
	const device Quad *quads [[buffer(0)]], constant Pass &pass [[buffer(1)]],
	const device float4 *extra [[buffer(3)]],
	const device Clip *clips [[buffer(4)]], const device Shape *shapes [[buffer(5)]],
	texture2d_array<float> masks [[texture(0)]], texture2d_array<float> colors [[texture(1)]],
	texture2d<float> image [[texture(2)]])
{
	constexpr sampler smooth(filter::linear, mip_filter::linear, address::clamp_to_edge);
	const device Quad &q = quads[in.quad];
	float cover = clip_coverage(in.position.xy + pass.origin, q.clip, clips, shapes);
	if (cover <= 0) return float4(0);
	float4 color = float4(q.color);
	switch (q.kind) {
	case SOLID: {
		// Box filter: also right for rectangles thinner than a pixel.
		float4 rect = q.rect;
		float2 a = (in.p - rect.xy) * in.scale, b = (rect.xy + rect.zw - in.p) * in.scale;
		float2 c = max(min(b, 0.5) + min(a, 0.5), 0.0);
		return premultiply(color) * (cover * c.x * c.y);
	}
	case BOX:
		return shade_box(in.p, in.scale, q, extra + q.extra) * cover;
	case MASK: {
		float2 texel = 0.5 / float2(masks.get_width(), masks.get_height());
		float4 uv = q.uv;
		return premultiply(color) * (cover * masks.sample(smooth, clamp(in.uv, uv.xy + texel, uv.zw - texel), q.extra, level(0)).r);
	}
	case COLOR: {
		float2 texel = 0.5 / float2(colors.get_width(), colors.get_height());
		float4 uv = q.uv;
		return colors.sample(smooth, clamp(in.uv, uv.xy + texel, uv.zw - texel), q.extra, level(0)) * (cover * color.a);
	}
	case SHADOW:
		return premultiply(color) * (cover * shade_shadow(in.p, in.scale, extra + q.extra));
	case LINE:
		return premultiply(color) * (cover * shade_line(in.p, in.scale, extra[q.extra]));
	case IMAGE: {
		bool layer = (q.extra & LAYER_UV) != 0;
		float4 uv = q.uv;
		float2 size = float2(image.get_width(), image.get_height());
		float2 at = layer ? in.uv / size : in.uv;
		// Explicit gradients: derivatives are undefined after the early return above.
		float2 unit = abs(uv.zw - uv.xy) / max(float2(q.rect[2], q.rect[3]) * in.scale, 1e-6);
		float lod = layer ? 0 : log2(max(max(unit.x * size.x, unit.y * size.y), 1.0));
		float4 texel = image.sample(smooth, at, level(lod));
		float shape = coverage(sd_round(in.p, q.rect, extra[q.extra & ~LAYER_UV]) * sqrt(in.scale.x * in.scale.y));
		return texel * float4(color.rgb * color.a, color.a) * (cover * shape);
	}
	case GRADIENT: {
		const device float4 *e = extra + q.extra;
		float shape = coverage(sd_round(in.p, q.rect, e[0]) * sqrt(in.scale.x * in.scale.y));
		return shade_gradient(in.p, e) * (cover * shape * color.a);
	}
	}
	return float4(0);
}
`
