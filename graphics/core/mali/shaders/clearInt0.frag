// SPDX-License-Identifier: BSD-3-Clause
// The Mali backend's clear of integer colour attachment 0 inside a pass (clear.vert): the push words' colour as it is. One shader serves
// the signed and the unsigned formats: the blend instruction's automatic register format lands the integer in the format's own type.
#version 460
layout(push_constant) uniform Clear { uvec4 colour; float depth; } clear;
layout(location = 0) out uvec4 outColor;
void main() { outColor = clear.colour; }
