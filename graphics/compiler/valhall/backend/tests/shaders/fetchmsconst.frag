#version 450
#extension GL_EXT_samplerless_texture_functions : enable
// A multisampled fetch of each of four samples by a constant sample index.
layout(set = 0, binding = 0) uniform texture2DMS tex;
layout(location = 0) out vec4 c0;
void main() {
  ivec2 p = ivec2(gl_FragCoord.xy);
  c0 = vec4(texelFetch(tex, p, 0).r, texelFetch(tex, p, 1).r, texelFetch(tex, p, 2).r, texelFetch(tex, p, 3).r);
}
