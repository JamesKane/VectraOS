#version 450
layout(set=0, binding=0, r32ui) uniform writeonly uimageBuffer u_texels;
void main() {
  imageStore(u_texels, gl_VertexIndex, uvec4(1));
  gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
}
