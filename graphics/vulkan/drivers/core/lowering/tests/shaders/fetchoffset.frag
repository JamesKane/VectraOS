// SPDX-License-Identifier: BSD-3-Clause
// A fetch with a constant offset.
#version 460
layout(set = 0, binding = 0) uniform sampler2D t;
layout(location = 0) flat in ivec2 p;
layout(location = 0) out vec4 color;
void main() {
  color = texelFetchOffset(t, p, 0, ivec2(1, 0));
}
