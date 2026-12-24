// Where a program without the floor starts: user_main(startup, 0). Assembly because it is the first instruction, on the stack its parent mapped.
    .text
    .globl _start
_start:
    bl      user_main                    // x0: the domain's handle; the stack is the kernel's
1:  b       1b

#include "../../floor/entry/stamp.S"
