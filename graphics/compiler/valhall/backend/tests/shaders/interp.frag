#version 450
layout(location = 0) in vec4 v;
layout(location = 1) in vec2 w[2];
layout(push_constant) uniform P { vec2 o; int s; int k; } p;
layout(location = 0) out vec4 c0;
layout(location = 1) out vec4 c1;
layout(location = 2) out vec4 c2;
layout(location = 3) out vec4 c3;
void main() {
  c0 = interpolateAtCentroid(v);
  c1 = interpolateAtSample(v, p.s);
  c2 = interpolateAtOffset(v, p.o);
  c3 = vec4(interpolateAtOffset(w[1], p.o), interpolateAtCentroid(w[0][1]), interpolateAtSample(w[1][p.k], p.s));
}
