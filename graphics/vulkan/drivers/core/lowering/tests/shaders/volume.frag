// SPDX-License-Identifier: BSD-3-Clause
// A 3D texture: the heap's texture of a volume.
#version 460
layout(set = 0, binding = 0) uniform sampler3D volume;
layout(location = 0) in vec3 uvw;
layout(location = 0) out vec4 color;
void main() { color = texture(volume, uvw); }
