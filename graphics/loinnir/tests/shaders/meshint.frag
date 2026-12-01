// SPDX-License-Identifier: BSD-3-Clause
// mesh.frag for an integer colour attachment: the vertex colour (0 to 1) times 100, rounded, as integers (at most 100, so the same bits
// serve the signed and the unsigned 8-bit formats).
#version 460
layout(location = 0) in vec4 color;
layout(location = 0) out uvec4 outColor;
void main() { outColor = uvec4(color * 100.0 + 0.5); }
