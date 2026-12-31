// HLSL source, compiled by d3dcompiler_47 at the first start. The same drawing as shaders_darwin.odin, line for line where the languages
// allow it: a change in one of them belongs into both. Struct layouts mirror scene.odin; structured buffers are packed without padding.
//
// Differences from Metal: SV_InstanceID does not count from the first instance of a draw call, so that comes in a constant buffer; extra
// is an index instead of a pointer.
#+private
package gfx

SHADER_SOURCE :: `
#define SOLID 0
#define BOX 1
#define MASK 2
#define COLOR 3
#define SHADOW 4
#define LINE 5
#define IMAGE 6
#define GRADIENT 7

#define STYLE_SOLID 0
#define STYLE_DASHED 1
#define STYLE_DOTTED 2
#define STYLE_DOUBLE 3
#define STYLE_WAVY 4

#define LAYER_UV 0x80000000u
#define PI 3.14159265358979323846
#define HALF_PI 1.57079632679489661923

struct Quad { float4 rect, uv, color; uint kind, clip, xform, extra; };
struct Xform { float4 m, t; };
struct Clip { float4 bounds; uint4 shape; };
struct Shape { float4 inv, inv_t, rect, radii; uint4 next; };

cbuffer Target : register(b0) { float2 target_origin; float2 target_size; };
cbuffer Batch : register(b1) { uint first_quad; uint3 batch_unused; };

StructuredBuffer<Quad> quads : register(t0);
StructuredBuffer<Xform> xforms : register(t1);
StructuredBuffer<float4> extra : register(t2);
StructuredBuffer<Clip> clips : register(t3);
StructuredBuffer<Shape> shapes : register(t4);
Texture2DArray<float4> masks : register(t5);
Texture2DArray<float4> colors : register(t6);
Texture2D<float4> image : register(t7);
SamplerState linear_clamp : register(s0);

struct Varying {
	float4 position : SV_Position;
	float2 p : TEXCOORD0;                         // local units; (along, across) for lines
	float2 uv : TEXCOORD1;
	nointerpolation float2 scale : TEXCOORD2;     // device pixels per local unit, x and y
	nointerpolation uint quad : TEXCOORD3;
};

Varying quad_vertex(uint vertex_id : SV_VertexID, uint instance_id : SV_InstanceID)
{
	uint index = first_quad + instance_id;
	Quad q = quads[index];
	Xform x = xforms[q.xform];
	float2 corner = float2(vertex_id & 1u, vertex_id >> 1u);
	float4 rect = q.rect;
	float2 scale = max(x.t.zw, 1e-6);
	Varying result;
	float2 p;
	if (q.kind == LINE) {
		float4 e = extra[q.extra];
		float2 along = (rect.zw - rect.xy) / e.w;
		float2 across = float2(-along.y, along.x);
		float pad = 1 / sqrt(scale.x * scale.y);
		float s = lerp(-pad - e.z, e.w + pad + e.z, corner.x);
		float t = lerp(-e.z - pad, e.z + pad, corner.y);
		p = rect.xy + along * s + across * t;
		result.p = float2(s, t);
	} else {
		// Room for the antialiased edge. Glyphs, masks and pixel-aligned solids need none.
		bool grow = q.kind != MASK && q.kind != COLOR && !(q.kind == SOLID && q.xform == 0);
		float2 pad2 = grow ? 1 / scale : float2(0, 0);
		p = lerp(rect.xy - pad2, rect.xy + rect.zw + pad2, corner);
		result.p = p;
	}
	float2 unit = (p - rect.xy) / max(rect.zw, 1e-6);
	result.uv = lerp(q.uv.xy, q.uv.zw, unit);
	float2 device_p = x.m.xy * p.x + x.m.zw * p.y + x.t.xy - target_origin;
	result.position = float4(device_p.x / target_size.x * 2 - 1, 1 - device_p.y / target_size.y * 2, 0, 1);
	result.scale = scale;
	result.quad = index;
	return result;
}

float coverage(float distance_px) { return saturate(0.5 - distance_px); }

// Metal rounds halves away from zero, HLSL to even. All values here are positive.
float round_up(float v) { return floor(v + 0.5); }

// radii: top-left, top-right, bottom-right, bottom-left
float pick_radius(float2 q, float4 radii) {
	return q.x < 0 ? (q.y < 0 ? radii.x : radii.w) : (q.y < 0 ? radii.y : radii.z);
}

float sd_round(float2 p, float4 rect, float4 radii) {
	float2 half_size = rect.zw * 0.5;
	float2 q = p - rect.xy - half_size;
	float r = pick_radius(q, radii);
	float2 d = abs(q) - half_size + r;
	return min(max(d.x, d.y), 0.0) + length(max(d, 0.0)) - r;
}

// Same with elliptic corners: the inner edge of a border whose sides differ.
float sd_inner(float2 p, float4 rect, float4 rx, float4 ry) {
	float2 half_size = rect.zw * 0.5;
	float2 q = p - rect.xy - half_size;
	float2 r = float2(pick_radius(q, rx), pick_radius(q, ry));
	float2 d = abs(q) - half_size;
	float2 k = d + r;
	float result = max(d.x, d.y);
	if (r.x > 0 && r.y > 0 && k.x > 0 && k.y > 0) {
		if (abs(r.x - r.y) < 1e-4) {
			result = length(k) - r.x;
		} else {
			float2 n = k / r;
			float f = length(n), g = length(n / r);
			if (g > 0) result = f * (f - 1) / g;
		}
	}
	return result;
}

// Distance in local units to a dash or dot pattern. s runs along the stroke of length total, t is the offset from its center.
float dash_distance(float s, float t, float total, float width, float scale, uint style, bool closed) {
	bool thick = width * scale >= 3;
	bool dots = style == STYLE_DOTTED;
	float on = dots ? width : width * (thick ? 2 : 3);
	float off = dots ? width : width * (thick ? 1 : 2);
	if (!closed && total <= on) return max(abs(s - total * 0.5) - total * 0.5, abs(t) - width * 0.5);
	float period, phase;
	if (closed) {
		period = total / max(1.0, round_up(total / (on + off)));
		phase = s;
	} else {
		// Starts and ends with a full dash.
		period = (total - on) / max(1.0, round_up((total - on) / (on + off)));
		phase = s - on * 0.5;
	}
	float index = round_up(phase / period);
	if (!closed) index = clamp(index, 0.0, round_up((total - on) / period));
	float u = phase - index * period;
	if (dots && thick) return length(float2(u, t)) - width * 0.5;
	return max(abs(u) - on * 0.5, abs(t) - width * 0.5);
}

// Position along the center line of a rounded border, clockwise from the end of the top-left corner.
float2 perimeter(float2 p, float4 rect, float4 radii, float inset) {
	float4 r = max(radii - inset, 0.0);
	float x0 = rect.x + inset, y0 = rect.y + inset, x1 = rect.x + rect.z - inset, y1 = rect.y + rect.w - inset;
	float top = max(x1 - x0 - r.x - r.y, 0.0), right = max(y1 - y0 - r.y - r.z, 0.0);
	float bottom = max(x1 - x0 - r.z - r.w, 0.0), left = max(y1 - y0 - r.w - r.x, 0.0);
	float s1 = top, s2 = s1 + HALF_PI * r.y, s3 = s2 + right, s4 = s3 + HALF_PI * r.z, s5 = s4 + bottom, s6 = s5 + HALF_PI * r.w, s7 = s6 + left;
	float total = s7 + HALF_PI * r.x;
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

float4 premultiply(float4 c) { return float4(c.rgb * c.a, c.a); }

float4 shade_box(float2 p, float2 scale2, float4 rect, float4 color, uint e) {
	float scale = sqrt(scale2.x * scale2.y);
	float4 radii = extra[e];
	float4 widths = extra[e + 1]; // top right bottom left
	uint style = uint(extra[e + 6].x);
	float outer = sd_round(p, rect, radii);
	float shape = coverage(outer * scale);
	float4 fill = premultiply(color);
	if (shape <= 0 || all(widths == 0)) return fill * shape;

	bool rounded = any(radii > 0);
	// A side without border must not leave a fringe at a fractional edge.
	float fringe = -1 / scale;
	float4 w = widths;
	if (!rounded) {
		if (widths.x <= 0) w.x = fringe;
		if (widths.y <= 0) w.y = fringe;
		if (widths.z <= 0) w.z = fringe;
		if (widths.w <= 0) w.w = fringe;
	}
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
	float depth[4] = { p.y - rect.y, rect.x + rect.z - p.x, rect.y + rect.w - p.y, p.x - rect.x };
	float side[4] = { widths.x, widths.y, widths.z, widths.w };
	float rel[4];
	int i;
	[unroll] for (i = 0; i < 4; i++) rel[i] = side[i] <= 0 ? 1e9 : depth[i] / max(side[i], 1e-6);
	int first = 0;
	[unroll] for (i = 1; i < 4; i++) if (rel[i] < rel[first]) first = i;
	int second = -1;
	float second_rel = 0;
	[unroll] for (i = 0; i < 4; i++) {
		if (i != first && side[i] > 0 && (second < 0 || rel[i] < second_rel)) {
			second = i;
			second_rel = rel[i];
		}
	}
	float width = side[first];
	float first_depth = depth[first];
	float first_rel = rel[first];
	float4 stroke = premultiply(extra[e + 2 + uint(first)]);
	if (second >= 0) {
		float4 other = premultiply(extra[e + 2 + uint(second)]);
		if (any(other != stroke)) {
			float slope = length(float2(1 / width, 1 / side[second]));
			stroke = lerp(other, stroke, saturate(0.5 + (second_rel - first_rel) / slope * scale));
		}
	}

	if (style == STYLE_DASHED || style == STYLE_DOTTED) {
		float d;
		if (rounded) {
			float2 s = perimeter(p, rect, radii, width * 0.5);
			d = dash_distance(s.x, -outer - width * 0.5, s.y, width, scale, style, true);
		} else {
			bool horizontal = first == 0 || first == 2;
			float along = horizontal ? p.x - rect.x : p.y - rect.y;
			d = dash_distance(along, first_depth - width * 0.5, horizontal ? rect.z : rect.w, width, scale, style, false);
		}
		band *= coverage(d * scale);
	} else if (style == STYLE_DOUBLE) {
		if (width * scale >= 3) {
			float stripe = max(1.0, round_up(width * scale / 3)) / scale;
			float across = rounded ? -outer : first_depth;
			float gap = max(stripe - across, across - (width - stripe)); // negative inside the gap
			band *= saturate(0.5 + gap * scale);
		}
	}
	float4 border = stroke * band;
	return (border + fill * (1 - border.a)) * shape;
}

// Gaussian-blurred rounded rectangle: exact along x, sampled along y.
float2 erf2(float2 x) {
	float2 s = sign(x), a = abs(x);
	float2 v = 1 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
	v *= v;
	return s - s / (v * v);
}
float shadow_row(float x, float y, float sigma, float corner, float2 half_size) {
	float delta = min(half_size.y - corner - abs(y), 0.0);
	float curved = half_size.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
	float2 integral = 0.5 + 0.5 * erf2((x + float2(-curved, curved)) * (sqrt(0.5) / sigma));
	return integral.y - integral.x;
}
float blurred_box(float2 p, float4 rect, float4 radii, float sigma, float scale) {
	if (sigma * scale < 0.25) return coverage(sd_round(p, rect, radii) * scale);
	float2 half_size = rect.zw * 0.5;
	float2 q = p - rect.xy - half_size;
	float corner = pick_radius(q, radii);
	float low = q.y - half_size.y, high = q.y + half_size.y;
	float start = clamp(-3 * sigma, low, high), end = clamp(3 * sigma, low, high);
	float step_y = (end - start) / 6;
	float y = start + step_y * 0.5;
	float value = 0;
	[unroll] for (int i = 0; i < 6; i++) {
		value += shadow_row(q.x, q.y - y, sigma, corner, half_size) * exp(-(y * y) / (2 * sigma * sigma)) / (sqrt(2 * PI) * sigma) * step_y;
		y += step_y;
	}
	return saturate(value);
}

float shade_shadow(float2 p, float2 scale2, uint e) {
	float scale = sqrt(scale2.x * scale2.y);
	float4 options = extra[e + 4];
	float shadow = blurred_box(p, extra[e], extra[e + 1], options.x, scale);
	float box = coverage(sd_round(p, extra[e + 2], extra[e + 3]) * scale);
	return options.y > 0 ? (1 - shadow) * box : shadow * (1 - box);
}

float shade_line(float2 p, float2 scale2, float4 e) {
	float scale = sqrt(scale2.x * scale2.y);
	float width = e.x, total = e.w;
	uint style = uint(e.y);
	float ends = max(-p.x, p.x - total);
	float d;
	if (style == STYLE_DASHED || style == STYLE_DOTTED) {
		d = dash_distance(p.x, p.y, total, width, scale, style, false);
	} else if (style == STYLE_DOUBLE) {
		d = max(abs(abs(p.y) - width) - width * 0.5, ends);
	} else if (style == STYLE_WAVY) {
		// One wave is 6 units long for a 1 unit stroke, like the squiggles of VS Code.
		float k = 2 * PI / (4 * width + 2);
		float wave = -width * sin(k * p.x);
		float slope = width * k * cos(k * p.x);
		d = max(abs(p.y - wave) / sqrt(1 + slope * slope) - width * 0.5, ends);
	} else {
		d = max(abs(p.y) - width * 0.5, ends);
	}
	return coverage(d * scale);
}

float4 shade_gradient(float2 p, uint e) {
	float4 ends = extra[e + 1];
	float2 axis = ends.zw - ends.xy;
	float t = dot(p - ends.xy, axis) / dot(axis, axis);
	uint count = uint(extra[e + 2].x);
	uint stops = e + 3; // premultiplied color, then offset
	float before = extra[stops + 1].x;
	float4 previous = extra[stops];
	float4 result = previous;
	if (t > before) {
		bool found = false;
		[loop] for (uint i = 1; i < count && !found; i++) {
			float4 next = extra[stops + i * 2];
			float offset = extra[stops + i * 2 + 1].x;
			if (t < offset) {
				result = lerp(previous, next, (t - before) / (offset - before));
				found = true;
			} else {
				result = next;
				previous = next;
				before = offset;
			}
		}
	}
	return result;
}

float clip_coverage(float2 px, uint index) {
	Clip clip = clips[index];
	float2 edge = saturate(min(px - clip.bounds.xy, clip.bounds.zw - px) + 0.5);
	float value = edge.x * edge.y;
	uint i = clip.shape.x;
	[loop] while (i != 0 && value > 0) {
		Shape s = shapes[i];
		float2 p = s.inv.xy * px.x + s.inv.zw * px.y + s.inv_t.xy;
		value *= coverage(sd_round(p, s.rect, s.radii) * s.inv_t.z);
		i = s.next.x;
	}
	return value;
}

float4 quad_fragment(Varying input) : SV_Target
{
	Quad q = quads[input.quad];
	float cover = clip_coverage(input.position.xy + target_origin, q.clip);
	float4 result = float4(0, 0, 0, 0);
	if (cover <= 0) return result;
	float4 color = q.color;
	float4 rect = q.rect;
	float4 uv = q.uv;
	float even_scale = sqrt(input.scale.x * input.scale.y);
	[branch] switch (q.kind) {
	case SOLID: {
		// Box filter: also right for rectangles thinner than a pixel.
		float2 a = (input.p - rect.xy) * input.scale, b = (rect.xy + rect.zw - input.p) * input.scale;
		float2 c = max(min(b, 0.5) + min(a, 0.5), 0.0);
		result = premultiply(color) * (cover * c.x * c.y);
		break;
	}
	case BOX:
		result = shade_box(input.p, input.scale, rect, color, q.extra) * cover;
		break;
	case MASK: {
		float3 size;
		masks.GetDimensions(size.x, size.y, size.z);
		float2 texel = 0.5 / size.xy;
		float mask = masks.SampleLevel(linear_clamp, float3(clamp(input.uv, uv.xy + texel, uv.zw - texel), q.extra), 0).r;
		result = premultiply(color) * (cover * mask);
		break;
	}
	case COLOR: {
		float3 size;
		colors.GetDimensions(size.x, size.y, size.z);
		float2 texel = 0.5 / size.xy;
		result = colors.SampleLevel(linear_clamp, float3(clamp(input.uv, uv.xy + texel, uv.zw - texel), q.extra), 0) * (cover * color.a);
		break;
	}
	case SHADOW:
		result = premultiply(color) * (cover * shade_shadow(input.p, input.scale, q.extra));
		break;
	case LINE:
		result = premultiply(color) * (cover * shade_line(input.p, input.scale, extra[q.extra]));
		break;
	case IMAGE: {
		bool layered = (q.extra & LAYER_UV) != 0;
		float2 size;
		image.GetDimensions(size.x, size.y);
		float2 at = layered ? input.uv / size : input.uv;
		// Explicit level: derivatives are undefined after the early return above.
		float2 unit = abs(uv.zw - uv.xy) / max(rect.zw * input.scale, 1e-6);
		float lod = layered ? 0 : log2(max(max(unit.x * size.x, unit.y * size.y), 1.0));
		float4 texel = image.SampleLevel(linear_clamp, at, lod);
		float shape = coverage(sd_round(input.p, rect, extra[q.extra & ~LAYER_UV]) * even_scale);
		result = texel * float4(color.rgb * color.a, color.a) * (cover * shape);
		break;
	}
	case GRADIENT: {
		float shape = coverage(sd_round(input.p, rect, extra[q.extra]) * even_scale);
		result = shade_gradient(input.p, q.extra) * (cover * shape * color.a);
		break;
	}
	default:
		break;
	}
	return result;
}
`
