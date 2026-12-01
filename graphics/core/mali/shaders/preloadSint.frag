// SPDX-License-Identifier: BSD-3-Clause
// The Mali backend's first pre-frame shader (valhall 08 section 8.10) for a signed integer target: as preload.frag, but the image
// is a signed integer texture and the colour a signed integer, which the pass's opaque blend stores in the raw tile as it is.
#version 460
layout(set = 0, binding = 0) uniform itexture2DArray textures[];
layout(set = 0, binding = 1) uniform sampler nearestSampler;
layout(location = 0) out ivec4 outColor;
void main() { outColor = texelFetch(isampler2DArray(textures[0], nearestSampler), ivec3(ivec2(gl_FragCoord.xy), gl_Layer), 0); }
