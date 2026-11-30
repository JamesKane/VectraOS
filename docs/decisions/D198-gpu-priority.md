# D198. The compositor's GPU work runs ahead of applications': a group's priority is the firmware's command stream group priority, high and realtime need a right the driver checks with the kernel (a system resource range of its own, held by the compositor alone), the core and Vulkan's `VK_KHR_global_priority` say the same four priorities (2026-11-29; amends D173 and D174)

With glmark2 running in a window, typing in an rc window was janky on the
Orange Pi 6 Plus (the installed system, 2026-11-29). The keys arrived on
time (xhci passed 180 to kbdfs and Radharc counted them) and Radharc's
lock and dispatcher were not starved, but its GPU compose took 9 to 10 ms
(`renderer gpu ... last 10363 us`, then `9144 us`) against about 0.8 ms
with the GPU idle, with `missed 1 frames` and the latch up to 0.7 ms late:
Radharc's one draw waited behind glmark2's work on the Mali. Every group
was at medium, so the firmware had no reason to prefer it.

## What the hardware and the firmware already do

panthor's spec (`../chinese-wall/specs/panthor`, 07 sections 7.5 and 7.6)
has the whole mechanism, and `drivers/gpu/mali/lib/Scheduler.swift` already
implemented it (D173): a group has a userspace priority 0 to 3 (low,
medium, high, realtime); each resident group has a 4-bit CSG priority in
`CSG_EP_REQ[31:28]`, 15 the highest, which the firmware arbitrates its
cores by; the host gives the selected groups 15, 14, 13 ... ordered by
userspace priority and then selection order, and rewrites a resident
group's priority with `ENDPOINT_CONFIG`; only realtime work preempts
mid-slice (a realtime group's new work runs a tick at once, and a resident
realtime group is not preempted); the others rotate on the 10 ms tick. The
driver refused high and realtime, "since no context holds the privilege".
So the mechanism stays and nothing new is invented: this decision is who
may use it, and how the layers above say it.

## The decision

### 1. One mechanism, the group's priority

A queue's priority is its group's priority, the one `createGroup` already
takes (`priority`, 0 low, 1 medium, 2 high, 3 realtime). There is no second
mechanism: no per-queue GPU priority (the CS priority inside a group stays
0, as it was), no context-wide priority, no hint. The scheduler is
unchanged: it reads the groups' priorities and picks slots and CSG
priorities, and its host tests (`SchedulerTests`) now check the compositor's
case: a realtime group with new work takes a slot at once from busy
applications when every slot is held, with CSG priority 15, and keeps it
while the applications rotate.

The compositor asks for **realtime**, not high. Realtime is what the
scheduler preempts for in the middle of a slice and what runs a tick at
once on new work; high waits for the next tick unless a slot is free, up to
10 ms, which is the whole of Radharc's frame. The compositor's work is
small (0.8 ms of a 16.7 ms frame), so it takes only a small share and the
applications keep the rest: a resident realtime group with nothing to do
is idle, and the idle pass hands its slot back.

### 2. Who may ask: a right the driver checks with the kernel

A context asks for low and medium (the default, as before). High and
realtime need a **right**: a handle to a resource of kind system and range
`CROI_RSRC_SYSTEM_GPU_PRIORITY_BASE` (base 18, a range of its own, one
wide), which the launcher makes for the one program whose bootfs manifest
says `gpupriority` (an app on the volume can't say it, manifest(6)). The
context shows it with one new call, `grantPriorities(right)` (since 6 of
`todhchai.gpu.csf.Context`); mali asks the kernel what the handle is
(`object_get_info`, RESOURCE: its kind, base and size), accepts only a
system resource of that range and size at least 1 (a ranged root, size 0,
the profile range and every other range are not it), keeps nothing of the
handle, and gives that one context the privileged priorities for its
groups from then on, until it closes. The reply says what the context may
ask for now. A refused handle changes nothing and answers `notPermitted`.
`createGroup` at a priority above what the context may have answers
`notPermitted` (it was `invalid`; `invalid` stays for a value above 3).

Why this and not another:

- **The kernel says who holds it, not a name or a claim.** A resource
  handle can't be forged or made by an app, and mali's check is the kernel's
  own answer about it.
- **A range of its own, because the profile range was too wide.** The first
  version used the profile range (the right to make scheduling profiles),
  which the audio service holds for its mixer's deadline. The owner
  (2026-11-29) wanted the compositor alone, so the right is its own range of
  the system resource, 18, and no other program is given it.
  `CROI_RSRC_SYSTEM_COUNT` is 19.
- **One mechanism for handing out ranges, and the whole root is gone from
  both.** `resource system` gave a program the system resource's ranged
  root, from which it could make a child of any range, this one too. The
  launcher already hands out single ranges by directive (`tracing`, `info`,
  `reload`); it gets two more, `profile` (range 10) and `gpupriority`
  (range 18), as arguments 4 and 5 of the program's system resource. Radharc's
  manifest says both (its latch thread's deadline and the GPU right), the
  audio service's says `profile` alone (its mixer's deadline), and neither
  has the root any more. The code that made the profile child itself takes
  the handed one.
- **What stays wide.** devmgr (power), crashd (power) and the peer bench
  still hold the whole system root and so could make range 18 too. They are
  bootfs's own services with no GPU work, and narrowing them to the ranges
  they use (`power`, and the others) is the same directive again, a change of
  its own; it is listed under "Left open". Nothing an app on the volume can
  say reaches any of this.

- **Per context, not per process.** The grant is a context's: another
  context of the same process has to show the right again, so a library
  that opens a context can't inherit more than the program meant. A program
  that holds the right sets `CSFContext.priorityRight` once (Radharc does,
  from its `gpupriority` handle, before it opens a renderer), and every context
  it opens shows it. An application sets nothing and has low and medium.
- **An application can't raise its own priority.** It has no such
  handle to show; asking `createGroup` for 2 or 3 is refused with
  `notPermitted`, and so is a Vulkan queue made at HIGH or REALTIME.

### 3. The core, the Vulkan layer and Loinnir

- **The core (`GPUDevice`)** has `priority`, `grantedPriorities` and
  `requestPriority(_:)` over `GPUPriority` (low, medium, high, realtime):
  a device's one group is made at the priority chosen before the first
  submit (a request after work has run at another priority is `invalid`);
  asking for what the process has no right to is a `.failed` answer with
  `GPUError.notPermittedCode` (6, the driver's own), which
  `GPUError.isNotPermitted` names. A device with no priorities (Venus's, a
  host's) has medium only, and `requestPriority` of another is
  `unsupported`.
- **Vulkan's `VK_KHR_global_priority` (1.4 core) and `VK_EXT_global_priority`**
  fit and are mapped one to one: LOW 128, MEDIUM 256, HIGH 512, REALTIME
  1024 are the core's four. The layer lists the extensions where the device
  has more than one priority; `VkQueueFamilyGlobalPriorityProperties` lists
  what this process may ask for (low and medium for an application; all four
  for a process that holds the right); `vkCreateDevice` reads the queue
  create info's `VkDeviceQueueGlobalPriorityCreateInfo` (medium when there
  is none) and answers `VK_ERROR_NOT_PERMITTED` for what the process lacks.
  The layer's one queue per device means one priority per device (a
  `VkDevice` is a core device, which is a Mali context with one group); the
  layer makes a core device per instance, so two instances may differ.
- **Loinnir and Radharc.** Radharc's renderer asks its core device for
  realtime when it is made and says what it got in `status`
  (`renderer compose median ... queue priority realtime`, or the refusal),
  so a desk composed without the right still works, at medium, as before.
  Loinnir's other programs ask for nothing.

### 4. State, not timing

`groupPriority(group)` (since 6) answers the priority a group was made at
and the CSG priority its slot holds (0xFFFF off a slot); mali's `status`
says the groups by priority, the contexts that hold the right, and each
high or realtime group's slot and CSG priority. The tests check state: a
context's group has the priority asked for; the CSG slot has the value the
scheduler computed and the firmware acknowledged
(`prioritiesAreWrittenForEverySlotThenAcknowledged` is the link's own); a
request without the right is refused; the resource check accepts the
GPU priority range only (the profile range, which audio has, is refused). No test judges a time. The effect is a measurement
(`docs/boards/orangepi-6-plus/vk.md`, "Does a busy GPU application slow
the compositor?"), reported, not judged.

## Left open

- devmgr, crashd and the peer bench still hold the whole system root (above); narrowing them to the ranges they use is a change of its own.
- A `VkDevice` after the first of an instance has its queue's priority
  fixed by the first submit; the layer makes one device per instance, so
  this only shows in a program that makes two devices of one instance at
  different priorities, which gets the first's.
- Compute preemption inside a running job (ghost.md section 11's "the
  driver preempts it") is the firmware's: a job already running on cores
  finishes its work-groups. How soon a realtime group gets cores while a
  long fragment job runs is the firmware's, and is what the board's
  measurement says.
