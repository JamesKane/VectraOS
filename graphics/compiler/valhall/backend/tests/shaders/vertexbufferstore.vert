#version 460
#extension GL_EXT_buffer_reference : require
layout(buffer_reference, std430) buffer Out { uint words[]; };
layout(push_constant) uniform Root { Out o; } root;
void main() {
  root.o.words[gl_VertexIndex] = 1u;
  gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
}
