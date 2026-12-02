// SPDX-License-Identifier: BSD-3-Clause
// A depth comparison sampler: an image with Depth set, sampled with a reference (OpImageSampleDrefImplicitLod).
#version 460
layout(set = 0, binding = 0) uniform sampler2DShadow shadowMap;
layout(location = 0) in vec3 uvz;
layout(location = 0) out vec4 color;
void main() { color = vec4(texture(shadowMap, uvz)); }
