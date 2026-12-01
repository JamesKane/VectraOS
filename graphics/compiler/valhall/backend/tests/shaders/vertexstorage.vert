#version 450
layout(set=0, binding=0, rgba8) uniform readonly image2D u_image;
layout(set=0, binding=1, r32ui) uniform readonly uimageBuffer u_texels;
layout(set=0, binding=2) uniform textureBuffer u_fetch;
layout(location = 0) out vec4 o_color;
void main() {
  ivec2 size = imageSize(u_image);
  vec4 a = imageLoad(u_image, ivec2(gl_VertexIndex % size.x, gl_VertexIndex / size.x));
  uint b = imageLoad(u_texels, gl_VertexIndex % imageSize(u_texels)).x;
  vec4 c = texelFetch(u_fetch, gl_VertexIndex);
  o_color = a + vec4(float(b)) + c;
  gl_Position = vec4(float(gl_VertexIndex) * 0.01, 0.0, 0.0, 1.0);
}
