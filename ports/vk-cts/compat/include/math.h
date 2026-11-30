// SPDX-License-Identifier: BSD-3-Clause
//
// vk-cts compat (vk-cts(8)): <math.h> and the functions the CTS calls that the libc's doesn't have (compat.c).
#pragma once

#include_next <math.h>

#ifdef __cplusplus
extern "C" {
#endif

double sinh(double x);
double cosh(double x);
double tanh(double x);
double asinh(double x);
double acosh(double x);
double atanh(double x);
double expm1(double x);
double log1p(double x);
double cbrt(double x);
double hypot(double x, double y);
float ldexpf(float x, int exponent);
float frexpf(float x, int *exponent);
float sinhf(float x);
float coshf(float x);
float tanhf(float x);
float asinhf(float x);
float acoshf(float x);
float atanhf(float x);
float expm1f(float x);
float log1pf(float x);
float cbrtf(float x);
float hypotf(float x, float y);

#ifdef __cplusplus
}
#endif
