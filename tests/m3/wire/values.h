// SPDX-License-Identifier: BSD-2-Clause
// One value that uses every type, for the codec tests and the fuzzer's seeds.
#pragma once
#include <string.h>
#include <wiretest/all.h>

#define STR(s) {sizeof(s) - 1, s}

static inline const struct all_everything *everything(void)
{
    static const struct all_pair pairs[] = {{1, 2, true, 3}, {4, 5, false, 6}};
    static const uint32_t numbers[] = {7, 8, 9};
    static const struct wire_string names[] = {STR("a"), STR(""), STR("h\xc3\xa9\xf0\x9f\x8c\xb2")};
    static const uint16_t few[] = {1, 2, 3};
    static const struct all_u16_vector nested[] = {{3, few}, {0, nullptr}, {1, few}};
    static const struct all_shape_circle circle = {42};
    static const struct all_shape_label label = {STR("label"), ALL_COLOR_BLUE};
    static const struct all_shape shapes[] = {
        {.tag = ALL_SHAPE_DOT},
        {.tag = ALL_SHAPE_CIRCLE, .circle = &circle},
        {.tag = ALL_SHAPE_PAIR, .pair = &pairs[1]},
        {.tag = ALL_SHAPE_LABEL, .label = &label},
    };
    static const uint32_t five = 5;
    static const bool flags[] = {true, false, true};
    static const enum all_color colors[] = {ALL_COLOR_RED, ALL_COLOR_GREEN};
    static const uint32_t *const holes[] = {&five, nullptr, &numbers[2]};
    static const uint8_t blob[] = {0, 1, 2, 0xff, 0x80};
    static const struct all_everything value = {
        .b = true,
        .u1 = 0x11,
        .u2 = 0x2222,
        .u4 = 0x33333333,
        .u9 = 0x4444444444444444,
        .s1 = -1,
        .s2 = -2,
        .s4 = -3,
        .s8 = -4,
        .color = ALL_COLOR_GREEN,
        .sign = ALL_SIGN_MINUS,
        .mode = ALL_MODE_ONE | ALL_MODE_FOUR,
        .text = STR("text"),
        .blob = {sizeof blob, blob},
        .oblob = {0, blob},
        .pairs = {2, pairs},
        .onumbers = {3, numbers},
        .names = {3, names},
        .nested = {3, nested},
        .shape = {.tag = ALL_SHAPE_CIRCLE, .circle = &circle},
        .shapes = {4, shapes},
        .opair = &pairs[0],
        .onumber = &five,
        .oshape = &shapes[3],
        .flags = {3, flags},
        .colors = {2, colors},
        .holes = {3, holes},
    };
    return &value;
}
