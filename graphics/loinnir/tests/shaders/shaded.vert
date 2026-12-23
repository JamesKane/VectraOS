// SPDX-License-Identifier: BSD-3-Clause
// Counts which vertices the hardware shades (VertexEnd.swift): each invocation adds one to the word of its vertex index. Nothing is drawn.
#version 460
#extension GL_EXT_buffer_reference : require

layout(buffer_reference, std430) buffer Shaded { uint times[64]; };
layout(push_constant) uniform Root { Shaded shaded; } root;

layout(location = 0) out vec4 color;

void main() {
  atomicAdd(root.shaded.times[gl_VertexIndex & 63], 1u);
  gl_Position = vec4(2.0, 2.0, 2.0, 1.0);
  color = vec4(0.0);
}
