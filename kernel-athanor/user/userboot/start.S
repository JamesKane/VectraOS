// [BM] The first user program (slice 10a): started by the kernel in a domain of its own, with its own Domain handle in x0.
// Written in assembly because it is the proof of the path (ELF in bootfs, a domain, a thread, the calls) before the Swift floor
// exists; userboot proper replaces it. It says one line through log_write and ends its own domain with domain_kill.
    .text
    .globl _start
_start:
    mov     x19, x0                          // the domain handle
    adr     x0, msg
    mov     x1, #(msg_end - msg)
    mov     x8, #32                          // log_write
    svc     #0
    mov     x0, x19
    mov     x1, #0
    mov     x8, #29                          // domain_kill(self, 0)
    svc     #0
1:  b       1b
    .balign 8
msg:
    .ascii  "athanor: userboot runs in its own domain, loaded from bootfs\n"
msg_end:
