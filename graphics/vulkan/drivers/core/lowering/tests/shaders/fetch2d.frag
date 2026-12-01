// SPDX-License-Identifier: BSD-3-Clause
// A fetch of a 2D image at a level and a coordinate the program doesn't check, for robust image access.
#version 460
layout(set = 0, binding = 0) uniform sampler2D tex;
layout(location = 0) flat in ivec2 p;
layout(location = 0) out vec4 color;
void main() {
  color = texelFetch(tex, p, 1);
}
