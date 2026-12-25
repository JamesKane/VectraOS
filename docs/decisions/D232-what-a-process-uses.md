# D232. The kernel counts each domain's CPU time and pages, and domain_info gives them (2026-12-25, decided by the owner)

Athanor counted neither, so proc(4), ps(1) and Inspector showed 0 for
every process, and `services.rss` and `desktop.rss` could not be judged.

- **Where they are read:** `domain_info(domain, what)`. `what` 0 is the
  state, the exit code and the live threads, as before; 1 is the usage: the
  CPU time in nanoseconds and the pages. It needs INSPECT, as before. No
  call is added, so D227's ceiling stays where it is.
- **CPU time is how long the domain's threads held a core**, the kernel's
  work for them and the interrupts taken meanwhile included. It is charged
  to the thread that ran, so a server's work for a client is the server's
  (Athanor's design 03 and 06).
- **It is counted for each thread and added up when asked.** A thread's
  total moves into its domain when it ends, and a reading includes the
  stretch a thread is running now. A reading is never below an earlier one.
- **User and system time aren't told apart.** That takes two more readings
  of the clock in every call.
- **Memory is the pages of RAM in the domain's tables.** A page that several
  domains map counts in each, so the sum over all processes is more than
  what is in use. Left out: device windows, the kernel's own records and
  page tables, and memory that is made but not mapped or not yet touched.
- **Whose the memory is, is worked out when asked** (`what` 2, approved by
  the owner the same day). Each frame's record already says how many table
  entries name it, so nothing is added to mapping or unmapping. A call walks
  the domain's mappings from an address on, one bounded hold of its lock (64
  pages), and returns where to go on, the pages the domain alone maps, and
  its share: a page divided by the entries that name it. The shares of all
  domains add up to the mapped memory in use.
- **ps and Inspector show the share**, so a heading's sum is true. A
  process's number then changes when another that shares pages with it
  starts or ends.
- **The launcher's `memory` file** gives each service's private bytes and
  its share, with what it started. The share includes the private bytes, so
  `services.rss` and `desktop.rss`, worded as private and scaled bytes, are
  sums of shares. Their limits aren't changed.
- **On the Orange Pi 6 Plus** (2026-12-25, f52e6699) the idle desktop's
  shares are 132,616,919 bytes, within `desktop.rss`'s 268,435,456, and the
  launcher's `memory` of 58 processes takes 1.66 ms to read.

What was passed over:

- **Private and shared counters kept at each map and unmap.** When a page
  goes from one mapping to two, the other domain would have to be found and
  its counter changed, on the path of every page fault.

- **One counter for each domain, added to at each switch.** Two cores that
  run threads of one server would pass its cache line back and forth, and
  the stretch a thread is running could be lost or counted twice between
  two reads.
- **The numbers in the plain `domain_info`.** One result is free and two are
  needed, and whoever only asks for the state would pay for the walk over
  the threads.
- **The time on the scheduling context.** Domains can share one, and a
  thread can be moved to another.
- **Sampling at the timer's ticks.** It misses whatever runs for less than a
  tick, which is most of what a server does.

In order: the pages, with proc, ps and Inspector; the time, once it is
decided whether a call hands its slice to the server, which changes the
same code; its cost on the Orange Pi 6 Plus against main of the same day,
well under 5% on calls and small GPU frames, or it goes back to the owner;
then the reading for the budgets.
