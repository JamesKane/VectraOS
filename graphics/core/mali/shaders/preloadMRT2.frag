// SPDX-License-Identifier: BSD-3-Clause
// The Mali backend's first pre-frame shader (valhall 08 section 8.10) for a pass that keeps its 2 colour attachments (preload.frag for
// each): colour k is texture k of the shader's own heap (an array of the pass's layers, read at the layer the shader runs for:
// gl_Layer, the frame argument), and the sampler (binding 8) its dummy one.
#version 460
layout(set = 0, binding = 0) uniform texture2DArray image0[];
layout(set = 0, binding = 1) uniform texture2DArray image1[];
layout(set = 0, binding = 8) uniform sampler nearestSampler;
layout(location = 0) out vec4 outColor0;
layout(location = 1) out vec4 outColor1;
void main() {
  ivec3 at = ivec3(ivec2(gl_FragCoord.xy), gl_Layer);
  outColor0 = texelFetch(sampler2DArray(image0[0], nearestSampler), at, 0);
  outColor1 = texelFetch(sampler2DArray(image1[0], nearestSampler), at, 0);
}
