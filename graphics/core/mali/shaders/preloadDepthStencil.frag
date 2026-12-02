// SPDX-License-Identifier: BSD-3-Clause
// The Mali backend's second pre-frame shader for a pass that keeps both the depth and the stencil of one image (valhall 08 sections
// 8.2.1.1 and 8.10): it fetches the depth plane (texture 0) and the stencil plane (texture 1) at the pixel and gives them as the
// fragment's depth and the stencil reference, which the frame shader's depth/stencil descriptor (the tests Always, written from the
// shader) puts in the tile. The planes are textures of the shader's own heap (arrays of the pass's layers, read at the layer the shader
// runs for: gl_Layer, the frame argument), and the sampler its dummy one.
#version 460
#extension GL_ARB_shader_stencil_export : require
layout(set = 0, binding = 0) uniform texture2DArray depthPlane[];
layout(set = 0, binding = 1) uniform sampler nearestSampler;
layout(set = 0, binding = 2) uniform utexture2DArray stencilPlane[];
void main() {
  ivec3 at = ivec3(ivec2(gl_FragCoord.xy), gl_Layer);
  gl_FragDepth = texelFetch(sampler2DArray(depthPlane[0], nearestSampler), at, 0).r;
  gl_FragStencilRefARB = int(texelFetch(usampler2DArray(stencilPlane[0], nearestSampler), at, 0).r);
}
