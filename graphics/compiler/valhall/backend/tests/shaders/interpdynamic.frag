#version 450
layout(location = 0) sample in vec2 w[3];
layout(push_constant) uniform P { int k; int c; } p;
layout(location = 0) out vec4 c0;
layout(location = 1) out vec4 c1;
void main() {
  c0 = vec4(interpolateAtCentroid(w[p.k]), w[p.k][p.c], w[p.k].y);
  c1 = vec4(interpolateAtCentroid(w[p.k][p.c]), interpolateAtOffset(w[p.k].y, vec2(0.0)), 0, 1);
}
