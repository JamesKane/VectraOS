// The C runtime functions Embedded Swift and the compiler call. Byte loops: correct before fast.
// (Written for Athanor.) If a later spike shows copying matters, replace them with measured code.
.text
.globl memcpy
memcpy:
    mov     x3, x0
1:  cbz     x2, 2f
    ldrb    w4, [x1], #1
    strb    w4, [x3], #1
    sub     x2, x2, #1
    b       1b
2:  ret
.globl memmove
memmove:
    cmp     x0, x1
    b.ls    memcpy
    add     x3, x0, x2
    add     x1, x1, x2
1:  cbz     x2, 2f
    ldrb    w4, [x1, #-1]!
    strb    w4, [x3, #-1]!
    sub     x2, x2, #1
    b       1b
2:  ret
.globl memset
memset:
    mov     x3, x0
1:  cbz     x2, 2f
    strb    w1, [x3], #1
    sub     x2, x2, #1
    b       1b
2:  ret
.globl memcmp
.globl bcmp
memcmp:
bcmp:
1:  cbz     x2, 2f
    ldrb    w3, [x0], #1
    ldrb    w4, [x1], #1
    subs    w3, w3, w4
    b.ne    3f
    sub     x2, x2, #1
    b       1b
2:  mov     w0, #0
    ret
3:  mov     w0, w3
    ret
