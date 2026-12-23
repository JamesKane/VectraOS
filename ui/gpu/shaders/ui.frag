// SPDX-License-Identifier: BSD-3-Clause
// UIGPU (D193): UICore's CPU renderer (ui/core/lib/Render.swift) as a fragment shader, into an sRGB target, so the
// hardware blends in linear light as Light does (D110). Each fragment is a pixel the CPU's loop visits, its centre at
// (x + 1/2, y + 1/2); it finds the colour and coverage the CPU finds there, quantized to the 255 steps the CPU
// blends at, and the blender does what Light's tables do. Colours come as sRGB and go out in light.
//   shape     the signed distance's coverage, the border band mixed in light, the glow under the whole of it
//   glyphs    a coverage atlas's texel, or the median of a distance field's three channels (bilinear, by hand, clamped
//             to the glyph's rectangle as the CPU's), through the text contrast curve, its direction from the ink's
//             luminance against the ground the lowering found under the glyph
//   image     the colour atlas's straight RGBA, its alpha times the quad's
//   materials a gradient, a bevel's band, stripes, checks or dots, with the shape's coverage
#version 460
#extension GL_EXT_nonuniform_qualifier : require
layout(set = 0, binding = 0) uniform texture2D textures[];
layout(set = 0, binding = 1) uniform sampler linearSampler;
layout(location = 0) flat in vec4 box;
layout(location = 1) flat in vec4 shape;
layout(location = 2) flat in uvec4 colors;
layout(location = 3) flat in uvec4 atlas;
layout(location = 4) flat in uvec4 heap;
layout(location = 5) flat in vec4 field;
layout(location = 0) out vec4 outColor;

const uint kShape = 0u, kCoverage = 2u, kField = 3u, kImage = 4u, kGradient = 5u, kBevel = 6u, kStripes = 7u,
           kChecks = 8u, kDots = 9u;
const float kSqrt2 = 1.4142135623730951;

// sRGB's transfer, decoded.
vec3 light(vec3 c) {
  return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
}
vec3 unpack(uint c) { return vec3((c >> 16) & 255u, (c >> 8) & 255u, c & 255u) / 255.0; }
float alphaOf(uint c) { return float(c >> 24); }  // 0 to 255

// Two ARGB colours mixed, `t` of the second, in light: the linear colour and the alpha (0 to 255), as Light.mix.
vec4 mixColors(uint a, uint b, float t) {
  if (t <= 0.0) return vec4(light(unpack(a)), alphaOf(a));
  if (t >= 1.0) return vec4(light(unpack(b)), alphaOf(b));
  float k = floor(t * 255.0 + 0.5) / 255.0;
  return vec4(mix(light(unpack(a)), light(unpack(b)), k), mix(alphaOf(a), alphaOf(b), k));
}

// The coverage a step takes: the alpha (0 to 255) times the coverage, rounded to a whole step, as the CPU's `Int(a + 0.5)`.
float steps(float a255, float cover) { return min(floor(a255 * cover + 0.5), 255.0); }

int floorDiv(int a, int b) { return a >= 0 ? a / b : -((-a + b - 1) / b); }

// The signed distance from p to the shape (Shapes.distance): negative inside.
float distanceTo(vec2 p) {
  vec2 h = box.zw * 0.5;
  float r = max(0.0, min(shape.x, min(h.x, h.y)));
  vec2 q = abs(p - (box.xy + h)) - h + r;
  float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
  uint cuts = atlas.z;
  if (cuts != 0u) {
    float limit = min(box.z, box.w) * 0.5;
    for (int i = 0; i < 4; i++) {
      float k = float((cuts >> uint(8 * i)) & 255u);
      if (k > 0.0) {
        float kk = min(k, limit);
        // The corner (cx, cy), and the directions into the box.
        vec2 c = vec2(i == 0 || i == 3 ? box.x : box.x + box.z, i < 2 ? box.y : box.y + box.w);
        vec2 s = vec2(i == 0 || i == 3 ? 1.0 : -1.0, i < 2 ? 1.0 : -1.0);
        vec2 uv = (p - c) * s;
        d = max(d, (kk - uv.x - uv.y) / kSqrt2);
      }
    }
  }
  return d;
}

// A glyph's contrast: the coverage (0 to 255) through the curve, as TextContrast.apply.
float contrast(float cover255, bool darker) {
  float g = 1.0 + float(heap.w) / 10.0;
  float c = cover255 / 255.0;
  return darker ? floor((1.0 - pow(1.0 - c, g)) * 255.0 + 0.5) : 255.0 - floor((1.0 - pow(c, g)) * 255.0 + 0.5);
}

float luminance(vec3 lin) { return 0.2126 * lin.r + 0.7152 * lin.g + 0.0722 * lin.b; }

// Text of `ink` at coverage `cover` (an integer, 0 to 255) and alpha `a` (0 to 255): its colour in light and its alpha,
// which is 0 where there is nothing to draw. (Only `main` writes the output and discards.)
vec4 text(uint ink, float cover, float a) {
  if (cover <= 0.0) return vec4(0.0);
  vec3 lin = light(unpack(ink));
  bool darker = luminance(lin) < luminance(light(unpack(atlas.w)));
  float c = contrast(cover, darker);
  float alpha = floor((c * min(a, 255.0) + 127.0) / 255.0 + 0.0001);
  return vec4(lin, alpha / 255.0);
}

vec4 texel(int i, int j, int w, int h) {
  uint tex = heap.y;
  ivec2 at = ivec2(int(atlas.x & 0xFFFFu) + clamp(i, 0, w - 1), int(atlas.x >> 16) + clamp(j, 0, h - 1));
  return texelFetch(nonuniformEXT(sampler2D(textures[nonuniformEXT(tex)], linearSampler)), at, 0);
}

void main() {
  uint kind = colors.x;
  ivec2 p = ivec2(floor(gl_FragCoord.xy));
  vec2 s = vec2(p) + 0.5;
  if (kind == kCoverage) {
    ivec2 at = ivec2(int(atlas.x & 0xFFFFu), int(atlas.x >> 16)) + (p - ivec2(int(box.x), int(box.y)));
    float cover = floor(texelFetch(nonuniformEXT(sampler2D(textures[nonuniformEXT(heap.x)], linearSampler)), at, 0).r * 255.0 + 0.5);
    vec4 t = text(colors.y, cover, alphaOf(colors.y));
    if (t.a <= 0.0) discard;
    outColor = t;
    return;
  }
  if (kind == kField) {
    int w = int(atlas.y & 0xFFFFu), h = int(atlas.y >> 16);
    if (w <= 1 || h <= 1) discard;
    float texels = shape.w;
    float u = (s.x - box.x) * texels - 0.5, v = (s.y - box.y) * texels - 0.5;
    int iu = int(u + 1.0) - 1, iv = int(v + 1.0) - 1;
    float fu = u - float(iu), fv = v - float(iv);
    vec3 a = texel(iu, iv, w, h).rgb, b = texel(iu + 1, iv, w, h).rgb;
    vec3 c = texel(iu, iv + 1, w, h).rgb, d = texel(iu + 1, iv + 1, w, h).rgb;
    vec3 t = (a * (1.0 - fu) + b * fu) * (1.0 - fv) + (c * (1.0 - fu) + d * fu) * fv;
    float median = max(min(t.r, t.g), min(max(t.r, t.g), t.b));
    float coverage = clamp((median - 0.5) * field.x / texels + 0.5, 0.0, 1.0);
    vec4 glyph = text(colors.y, floor(coverage * 255.0 + 0.5), alphaOf(colors.y));
    if (glyph.a <= 0.0) discard;
    outColor = glyph;
    return;
  }
  if (kind == kImage) {
    ivec2 at = ivec2(int(atlas.x & 0xFFFFu), int(atlas.x >> 16)) + (p - ivec2(int(box.x), int(box.y)));
    vec4 t = texelFetch(nonuniformEXT(sampler2D(textures[nonuniformEXT(heap.z)], linearSampler)), at, 0);
    float a = floor(t.a * 255.0 + 0.5);
    float alpha = floor((a * alphaOf(colors.y) + 127.0) / 255.0 + 0.0001);
    if (alpha <= 0.0) discard;
    outColor = vec4(light(t.rgb), alpha / 255.0);
    return;
  }
  float d = distanceTo(s);
  float outer = clamp(0.5 - d, 0.0, 1.0);
  if (kind == kShape) {
    float border = shape.y, glow = shape.z;
    float inner = border > 0.0 ? clamp(0.5 - (d + border), 0.0, 1.0) : 1.0;
    vec4 color = border > 0.0 ? mixColors(colors.z, colors.y, inner) : vec4(light(unpack(colors.y)), alphaOf(colors.y));
    // The glow, under the whole shape: full within it, fading past its edge; not drawn where the shape hides it.
    float ga = 0.0;
    if (glow > 0.0 && d < glow && alphaOf(colors.w) > 0.0 && !(outer >= 1.0 && color.a == 255.0)) {
      float t = 1.0 - max(d, 0.0) / glow;
      ga = steps(alphaOf(colors.w), t * t);
    }
    float sa = outer > 0.0 ? steps(color.a, outer) : 0.0;
    // The shape over the glow, as two blends in light: premultiplied, then straight again for the one blend.
    float a1 = ga / 255.0, a2 = sa / 255.0;
    float outA = a2 + a1 * (1.0 - a2);
    if (outA <= 0.0) discard;
    vec3 rgb = (color.rgb * a2 + light(unpack(colors.w)) * a1 * (1.0 - a2)) / outA;
    outColor = vec4(rgb, outA);
    return;
  }
  // The materials.
  float cover = outer;
  if (kind == kBevel) {
    cover -= clamp(0.5 - (d + shape.y), 0.0, 1.0);
  }
  if (cover <= 0.0) discard;
  vec4 color;
  int half_ = max(1, int(shape.y) / 2), ox = int(box.x), oy = int(box.y);
  if (kind == kGradient) {
    float rad = radians(shape.w);
    vec2 dir = vec2(cos(rad), sin(rad));
    vec2 c = box.xy + box.zw * 0.5;
    float span = abs(box.z * dir.x) + abs(box.w * dir.y);
    float t = span > 0.0 ? 0.5 + dot(s - c, dir) / span : 0.0;
    float st = t <= 0.0 ? -1.0 : t >= 1.0 ? 256.0 : floor(t * 255.0 + 0.5);
    color = st < 0.0 ? mixColors(colors.y, colors.z, 0.0) : st > 255.0 ? mixColors(colors.y, colors.z, 1.0)
                                                                      : mixColors(colors.y, colors.z, st / 255.0);
  } else if (kind == kBevel) {
    float e = 0.25;
    float nx = distanceTo(s + vec2(e, 0.0)) - distanceTo(s - vec2(e, 0.0));
    float ny = distanceTo(s + vec2(0.0, e)) - distanceTo(s - vec2(0.0, e));
    color = mixColors(nx + ny <= 0.0 ? colors.y : colors.z, 0u, 0.0);
  } else if (kind == kStripes) {
    bool first = (floorDiv((p.x - ox) - (p.y - oy), half_) & 1) == 0;
    color = mixColors(first ? colors.y : colors.z, 0u, 0.0);
  } else if (kind == kChecks) {
    bool first = ((floorDiv(p.x - ox, half_) + floorDiv(p.y - oy, half_)) & 1) == 0;
    color = mixColors(first ? colors.y : colors.z, 0u, 0.0);
  } else {  // dots: a disc half the period across at each cell's centre
    float period = float(2 * half_);
    float ux = float(p.x - ox) + 0.5, uy = float(p.y - oy) + 0.5;
    float fx = ux - period * float(floorDiv(int(ux), 2 * half_)) - period / 2.0;
    float fy = uy - period * float(floorDiv(int(uy), 2 * half_)) - period / 2.0;
    float r = length(vec2(fx, fy)) - period / 4.0;
    color = mixColors(colors.z, colors.y, clamp(0.5 + r, 0.0, 1.0));
  }
  float a = steps(color.a, cover);
  if (a <= 0.0) discard;
  outColor = vec4(color.rgb, a / 255.0);
}
