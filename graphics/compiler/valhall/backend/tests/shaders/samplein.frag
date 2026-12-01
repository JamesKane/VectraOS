#version 450
layout(location = 0) sample in vec2 a;
layout(location = 1) centroid in vec2 b;
layout(location = 2) in vec2 c;
layout(location = 3) in vec2 d;
layout(location = 0) out vec4 c0;
layout(location = 1) out vec4 c1;
void main() {
  c0 = vec4(a, b);
  c1 = vec4(c, d);
}
