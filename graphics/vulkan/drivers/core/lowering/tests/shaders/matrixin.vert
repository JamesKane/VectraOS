#version 450
// A matrix input takes a location for each column.
layout(location = 0) in mat3x2 m;
void main() { gl_Position = vec4(m[0].x + 10.0 * m[0].y, m[1].x + 10.0 * m[1].y, m[2].x + 10.0 * m[2].y, 1.0); }
