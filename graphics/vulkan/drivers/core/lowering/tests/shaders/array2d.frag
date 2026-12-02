// SPDX-License-Identifier: BSD-3-Clause
// A 2D array texture: the heap's texture of an arrayed image, and a texel fetched from it by integer coordinates and a layer.
#version 460
layout(set = 0, binding = 0) uniform sampler2DArray layers;
layout(location = 0) in vec3 uvw;
layout(location = 0) out vec4 color;
void main() { color = texture(layers, uvw) + texelFetch(layers, ivec3(1, 2, 3), 0); }
