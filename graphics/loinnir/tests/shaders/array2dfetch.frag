// SPDX-License-Identifier: BSD-3-Clause
// A 2D array texture fetched at the quad's texel and the layer the root gives (the texture is 4 by 4).
#version 460
#extension GL_EXT_nonuniform_qualifier : require
#extension GL_EXT_samplerless_texture_functions : require
layout(set = 0, binding = 0) uniform texture2DArray textures[];
layout(set = 0, binding = 1) uniform sampler samplers[];
layout(location = 0) in vec2 uv;
layout(location = 1) flat in uint textureIndex;
layout(location = 2) flat in uint samplerIndex;
layout(location = 3) flat in vec4 extra;
layout(location = 4) flat in vec4 direction;
layout(location = 0) out vec4 outColor;
void main() {
  ivec2 t = min(ivec2(uv * 4.0), ivec2(3));
  outColor = texelFetch(textures[nonuniformEXT(textureIndex)], ivec3(t, int(extra.y + 0.5)), 0);
}
