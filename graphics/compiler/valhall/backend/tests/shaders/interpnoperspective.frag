#version 450
layout(location = 0) noperspective in vec2 v;
layout(location = 0) out vec4 c0;
void main() {
  c0 = vec4(interpolateAtOffset(v, vec2(0.25)), 0, 1);
}
