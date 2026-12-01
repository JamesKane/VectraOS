#version 450
layout(location = 0) in vec4 pos;
layout(location = 1) in vec2 scr;
layout(location = 0) out vec2 a[2];
layout(location = 2) centroid out vec2 b[2];
layout(location = 4) out vec2 c[6];
void main() {
  gl_Position = pos;
  a[0] = vec2(-70.3, 42.1);
  a[1] = scr;
  b[0] = vec2(7.7, -3.2);
  b[1] = scr;
  for (int i = 0; i < 6; i++) c[i] = scr + vec2(i);
}
