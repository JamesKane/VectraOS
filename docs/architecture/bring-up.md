# Arch bring-up checklist

Faults that QEMU mostly does not show (F-kernel-26). Go through it for each new
architecture or board, and when the entry, start-up or interrupt code changes.

| Check | Where it is met now | Shown by |
|---|---|---|
| NMI, double fault, machine check and debug have their own stacks, so none runs on a user stack in the `syscall` entry window | amd64 IST entries | review |
| A core that did not start in time cannot run later on memory given to something else | the trampoline page is never freed, and no core is started after one fails | review |
| Cache maintenance steps by the line size the CPU reports, never a constant | arm64 `ctr_el0` (kernel and boot stage) | board |
| The local APIC is disabled before x2APIC mode is left | amd64 APIC set-up | review; QEMU's firmware does not enable x2APIC |
| A TSC-deadline write is fenced | not used: the timer is one-shot count | review |
| Legacy interrupt controllers are moved clear and masked | amd64 8259s | review |
| Interrupt translation unmaps sync the target core, and no table is freed while a stalled unit may read it | M4, with the ITS | M4 |
| Warm boot checks that LPIs are off before their tables' memory is used again | M5, with warm boot | M5 |
