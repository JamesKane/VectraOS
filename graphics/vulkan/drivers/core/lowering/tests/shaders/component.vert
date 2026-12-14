// SPDX-License-Identifier: BSD-3-Clause
// Two inputs packed into one location.
#version 460
layout(location = 0, component = 0) in float a;
layout(location = 0, component = 2) in float b;
void main() {
  gl_Position = vec4(a, b, 0.0, 1.0);
}
