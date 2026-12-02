// SPDX-License-Identifier: BSD-3-Clause
// The quad's own derivatives of the coordinate, in red and green (1 where a pixel of the tile advances one eighth of the coordinate).
#version 460
layout(location = 0) in vec2 uv;
layout(location = 1) flat in uint textureIndex;
layout(location = 2) flat in uint samplerIndex;
layout(location = 3) flat in vec4 extra;
layout(location = 4) flat in vec4 direction;
layout(location = 0) out vec4 outColor;
void main() {
  outColor = vec4(abs(dFdx(uv.x)) * 8.0, abs(dFdy(uv.y)) * 8.0, 0.0, 1.0);
}
