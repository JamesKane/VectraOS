// SPDX-License-Identifier: BSD-3-Clause
// The Mali backend's first pre-frame shader (valhall 08 section 8.10) for a pass that keeps its 8 colour attachments (preload.frag for
// each): colour k is texture k of the shader's own heap (an array of the pass's layers, read at the layer the shader runs for:
// gl_Layer, the frame argument), and the sampler (binding 8) its dummy one.
#version 460
layout(set = 0, binding = 0) uniform texture2DArray image0[];
layout(set = 0, binding = 1) uniform texture2DArray image1[];
layout(set = 0, binding = 2) uniform texture2DArray image2[];
layout(set = 0, binding = 3) uniform texture2DArray image3[];
layout(set = 0, binding = 4) uniform texture2DArray image4[];
layout(set = 0, binding = 5) uniform texture2DArray image5[];
layout(set = 0, binding = 6) uniform texture2DArray image6[];
layout(set = 0, binding = 7) uniform texture2DArray image7[];
layout(set = 0, binding = 8) uniform sampler nearestSampler;
layout(location = 0) out vec4 outColor0;
layout(location = 1) out vec4 outColor1;
layout(location = 2) out vec4 outColor2;
layout(location = 3) out vec4 outColor3;
layout(location = 4) out vec4 outColor4;
layout(location = 5) out vec4 outColor5;
layout(location = 6) out vec4 outColor6;
layout(location = 7) out vec4 outColor7;
void main() {
  ivec3 at = ivec3(ivec2(gl_FragCoord.xy), gl_Layer);
  outColor0 = texelFetch(sampler2DArray(image0[0], nearestSampler), at, 0);
  outColor1 = texelFetch(sampler2DArray(image1[0], nearestSampler), at, 0);
  outColor2 = texelFetch(sampler2DArray(image2[0], nearestSampler), at, 0);
  outColor3 = texelFetch(sampler2DArray(image3[0], nearestSampler), at, 0);
  outColor4 = texelFetch(sampler2DArray(image4[0], nearestSampler), at, 0);
  outColor5 = texelFetch(sampler2DArray(image5[0], nearestSampler), at, 0);
  outColor6 = texelFetch(sampler2DArray(image6[0], nearestSampler), at, 0);
  outColor7 = texelFetch(sampler2DArray(image7[0], nearestSampler), at, 0);
}
