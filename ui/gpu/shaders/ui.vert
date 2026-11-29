// SPDX-License-Identifier: BSD-3-Clause
// UIGPU (D193): UICore's display list drawn by Loinnir. One instance a quad, 80 bytes: UIQuad's 64 (ui/core
// DisplayList.swift), then its clip in whole pixels (x0, y0, x1, y1) as the CPU renderer reads it. The root points
// at a header, then the instances. Each instance draws the pixels the CPU renderer visits for its kind (a shape and
// its glow, a glyph's atlas rectangle, an image's, a material's box), within its clip, so a pixel is the one the CPU's
// loop reaches, and the fragment shader finds its colour and coverage as the CPU does.
#version 460
#extension GL_EXT_buffer_reference : require
struct Inst {
  vec4 box;     // x, y, width, height
  vec4 shape;   // corner, border, glow, scale
  uvec4 colors; // kind, fill, stroke, glow colour
  uvec4 atlas;  // atlasX | atlasY << 16, atlasWidth | atlasHeight << 16, cuts, the ground under a glyph
  ivec4 clip;   // x0, y0, x1, y1
};
layout(buffer_reference, std430) readonly buffer Params {
  vec4 screen;  // the target's size in pixels
  uvec4 heap;   // the coverage atlas, the field atlas, the image atlas (heap indices), the text contrast's step
  vec4 field;   // the distance fields' range in texels
  Inst quads[];
};
layout(push_constant) uniform Root { Params params; } root;
layout(location = 0) flat out vec4 box;
layout(location = 1) flat out vec4 shape;
layout(location = 2) flat out uvec4 colors;
layout(location = 3) flat out uvec4 atlas;
layout(location = 4) flat out uvec4 heap;
layout(location = 5) flat out vec4 field;

const uint kShape = 0u, kCoverage = 2u, kImage = 4u;

void main() {
  vec2 corners[6] = vec2[](vec2(0, 0), vec2(1, 0), vec2(0, 1), vec2(1, 0), vec2(1, 1), vec2(0, 1));
  Inst q = root.params.quads[gl_InstanceIndex];
  box = q.box;
  shape = q.shape;
  colors = q.colors;
  atlas = q.atlas;
  heap = root.params.heap;
  field = root.params.field;
  // The pixels the CPU renderer's loop for this kind visits, within the clip: [lo, hi).
  ivec2 lo, hi;
  uint kind = q.colors.x;
  if (kind == kShape) {
    float reach = max(q.shape.z, 0.0) + 1.0;
    lo = ivec2(int(q.box.x - reach), int(q.box.y - reach));
    hi = ivec2(int(q.box.x + q.box.z + reach) + 1, int(q.box.y + q.box.w + reach) + 1);
  } else if (kind == kCoverage || kind == kImage) {
    lo = ivec2(int(q.box.x), int(q.box.y));
    hi = lo + ivec2(int(q.atlas.y & 0xFFFFu), int(q.atlas.y >> 16));
  } else {  // a distance field's glyph, and the materials
    lo = ivec2(int(q.box.x), int(q.box.y));
    hi = ivec2(int(q.box.x + q.box.z) + 1, int(q.box.y + q.box.w) + 1);
  }
  lo = max(lo, q.clip.xy);
  hi = min(hi, q.clip.zw);
  if (hi.x <= lo.x || hi.y <= lo.y) {
    gl_Position = vec4(0.0, 0.0, 0.0, 1.0);  // nothing to draw: this instance's triangles are empty
    return;
  }
  vec2 p = mix(vec2(lo), vec2(hi), corners[gl_VertexIndex]);
  gl_Position = vec4(p / root.params.screen.xy * 2.0 - 1.0, 0.0, 1.0);
}
