#version 450
#extension GL_EXT_nonuniform_qualifier : require
// Images and samplers passed to functions: a variable, an element of an array chosen by a constant and by the program, and a
// parameter passed on.
layout(set = 0, binding = 0) uniform sampler2D one;
layout(set = 0, binding = 1) uniform sampler2D four[4];
layout(push_constant) uniform Push { uint which; };
layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 colour;

float inner(sampler2D s, float u) { return texture(s, vec2(u, u)).x; }
float outer(sampler2D s, float u) { return inner(s, u) + float(textureSize(s, 0).x); }

void main() { colour = vec4(outer(one, uv.x), outer(four[2], uv.y), outer(four[nonuniformEXT(which)], uv.x), 1.0); }
