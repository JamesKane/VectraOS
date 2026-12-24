// conf_wait_hints: the instructions a program waits with, one of each: assembly because they are instructions. arm64: `wfe`, first with an event there,
// which it takes, then with none, which the next event ends; and `wfi`. amd64: `pause`.
    .text
    .globl conf_wait_hints
conf_wait_hints:
#if defined(__aarch64__)
    sevl
    wfe
    wfe
    wfi
#else
    pause
#endif
    ret
#if defined(__ELF__)
    .section .note.GNU-stack, "", %progbits
#endif
