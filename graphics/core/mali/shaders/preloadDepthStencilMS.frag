// SPDX-License-Identifier: BSD-3-Clause
// preloadDepthStencil.frag for a multisampled image: each sample of both planes (texture 0 the depth, texture 2 the stencil), run once
// for each sample (per-sample shading), as preloadDepthMS.frag and preloadStencilMS.frag do for one plane.
#version 460
#extension GL_ARB_shader_stencil_export : require
layout(set = 0, binding = 0) uniform texture2DMSArray depthPlane[];
layout(set = 0, binding = 1) uniform sampler nearestSampler;
layout(set = 0, binding = 2) uniform utexture2DMSArray stencilPlane[];
void main() {
  ivec3 at = ivec3(ivec2(gl_FragCoord.xy), gl_Layer);
  gl_FragDepth = texelFetch(sampler2DMSArray(depthPlane[0], nearestSampler), at, gl_SampleID).r;
  gl_FragStencilRefARB = int(texelFetch(usampler2DMSArray(stencilPlane[0], nearestSampler), at, gl_SampleID).r);
}
