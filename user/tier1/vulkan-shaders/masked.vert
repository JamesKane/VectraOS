#version 460
// vulkan-test's masked-samples case: a position of two floats from the vertex buffer, at depth 1 (the vertex shader of the
// CTS's empty-fragment-shader case that draws to a four-sample depth image under a sample mask).
layout(location = 0) in vec2 inPos;
out gl_PerVertex {
  vec4 gl_Position;
};

void main() {
  gl_Position = vec4(inPos, 1.0, 1.0);
}
