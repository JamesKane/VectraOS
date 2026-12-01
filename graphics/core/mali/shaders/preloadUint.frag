// SPDX-License-Identifier: BSD-3-Clause
// The Mali backend's first pre-frame shader (valhall 08 section 8.10) for an unsigned integer target: as preload.frag, but the
// image is an unsigned integer texture and the colour an unsigned integer, which the pass's opaque blend stores in the raw tile
// as it is (the blend instruction's automatic register format, valhall 09 section 9.8).
#version 460
layout(set = 0, binding = 0) uniform utexture2DArray textures[];
layout(set = 0, binding = 1) uniform sampler nearestSampler;
layout(location = 0) out uvec4 outColor;
void main() { outColor = texelFetch(usampler2DArray(textures[0], nearestSampler), ivec3(ivec2(gl_FragCoord.xy), gl_Layer), 0); }
