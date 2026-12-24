// Where a program without the floor starts: user_main(startup, 0). Assembly because it is the first instruction, on the stack its parent mapped.
    .text
    .globl _start
_start:
    and     $-16, %rsp                  // entered as if called (rsp + 8 aligned): align, so the call below makes user_main's entry right
    call    user_main                    // rdi: the domain's handle; the stack is the kernel's
1:  jmp     1b

#include "../../floor/entry/stamp.S"
