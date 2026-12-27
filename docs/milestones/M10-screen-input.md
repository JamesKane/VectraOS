# M10: Screen and input (high-level design)

## Goal

A person at the board types and points at windows: USB keyboard and mouse,
the display engine driving a monitor, a compositor rendering on the CPU, with
the trusted prompt and lock. The same in QEMU.

## Scope

| In | Out |
|---|---|
| xHCI, hubs, HID; the input service ([drivers](../design/drivers.md) §3.10 USB, Input; [services](../design/services.md) §3.9) | USB storage and SD (M12); EHCI |
| Linlon-D6 and DisplayPort transmitter, display class, EDID, hotplug (drivers §3.10 Display, §6.4); second SMMUv3 unit | GPU, any GPU renderer, video, capture |
| provider claims the two above need: power domains, clocks, resets, pins/GPIO, PHY, I2C, SCMI (drivers §3.6, §6.7) | power and thermal policy (M12) |
| compositor: windows, stacking, focus, workspaces, tiling, clipboard, drag, menu-bar strip, prompt, lock, providers ([desktop](../design/desktop.md) §2-§4) | notices, studio, theme effects (desktop §1) |
| SDK window and event layer (desktop §3.10); text stack and theme process sufficient for frames and prompt (§3.16, §4.10) | widgets, apps, settings service (M11); compiled-in defaults here |
| console on the boot framebuffer handing over (services §3.8) | a second renderer |

## Needs

| From | What |
|---|---|
| M3, M4 | launcher and per-client services; devmgr, leases, DMA, interrupts |
| M6 | ACPI, ITS, PCIe and SMMUv3 on the board; `platform_framebuffer` |
| M8 | module reload, so compositor and providers are built hackable from the start (desktop §3.11) |
| M9 | lock flag and grants in the trusted store; `keyd` asker; theme files on the volume (built-in face and theme without it) |

## Parts and how they fit

```
xhci host (+ hubs, HID) ──records──> input ──one event stream──> compositor <── apps (SDK)
providers (clock, reset, PHY, I2C) ──claims──> dptx <─ display.link ─> linlon <── present ── compositor
theme process ──resolved theme image──> compositor, apps      factotum ── lock client ──> compositor
```

- The compositor picks the first display with an enabled output, else the boot framebuffer (desktop §4.3). The framebuffer path comes first and stays as the fallback.
- QEMU: `qemu-xhci` with `usb-kbd`/`usb-mouse` exercises the real USB stack; display is virtio-gpu 2D behind the same display class (drivers §3.10). amd64 builds throughout.
- Both display-unit and provider work exist only on the board; model-device host tests cover sequencing.

## Interfaces others rely on

| Interface | Users |
|---|---|
| compositor protocol and event queue (desktop §3.1-3.3), SDK restart contract | toolkit, terminal, deskbar, tracker (M11) |
| shortcuts, prompt, lock (§3.6); window-manager protocol | M11 programs; launcher and factotum |
| input tree (`cons`, `kbd`, `mouse`) and injection ports (services §3.9) | console, terminal, tests |
| USB bus library: asynchronous transfers, removal | M12 storage |
| provider claim capabilities | M12 audio, thermal, RTC |
| text library API and atlas (desktop §3.16) | M11 |

## Order of work

1. Compositor, SDK window layer and input service in QEMU on virtio-gpu and `qemu-xhci`.
2. Text core with the built-in face; theme process; frames.
3. Board: provider claims, then xHCI and HID (compositor on the boot framebuffer, which needs no display driver).
4. Trusted prompt, lock, factotum lock client; `keyd` through the prompt.
5. Board: display SMMU takeover with scanout live, then linlon and dptx, mode set, hotplug, scale.
6. Module builds of compositor and providers; budgets.

Step 3 gives a usable desktop before the riskiest step.

## Findings to close

F-desktop-01, -03, -04, -05, -06, -07, -08, -10, -12, -13, -14, -15, -16, -17,
-18, -19, -30, -32, -33, -51, -52, -53, -54;
F-drivers-06 (USB and display removal), -12, -13, -31, -32, -37, -38, -46, -47, -48, -52;
F-services-32, -33, -35; F-graphics-45, -51.

## Low-level designs

| Id | Title | Must settle | Reviewer |
|---|---|---|---|
| M10-1 | Compositor protocol and SDK | wire types, image loan and timeline release, peer death, event coalescing and `lost`, present and configure sequencing, restart replay | Fable: shared memory, and an interface every app builds on |
| M10-2 | Compositor core and trusted path | state thread and frame snapshot, damage rect list, focus passes, input routing order, prompt and lock drawing and input ownership, secret buffers, layout provider answers | Fable: concurrency and trust |
| M10-3 | USB host, HID and input | ring ownership, DMA lifetimes, hub and enumeration state, asynchronous submit and cancel, error and controller reset, removal with held keys, hostile descriptors | Fable: DMA memory safety, and a bus interface M12 builds on. xHCI is `unconfined` (decision 27) |
| M10-4 | Display engine, link and display SMMU | claiming a live unit without faulting scanout, image lifetime against the engine, mode-set and teardown order, `lost` and recovery, link training state | Fable: isolation (IOMMU) and memory safety |
| M10-5 | Provider claims | typed claims, reference counts, release on consumer death, provider restart without glitching, power-up as data | Fable: interface many drivers build on. If M6 or M7 already designed it, this is only the delta |
| M10-6 | Text stack and theme process | run and cluster API, fallback, atlas ownership, parser limits, the published theme image and how a reader validates it | Fable: interface many components build on; isolation from hostile fonts |

## Hardware sessions

| Session | The person |
|---|---|
| H10-1 USB | plugs keyboard, mouse and a hub into named ports; types a shown line; unplugs while holding a key; replugs; repeats after a warm boot |
| H10-2 prompt and lock | with the boot framebuffer: looks at the prompt, tries to click through it, locks, unlocks, enters the volume passphrase |
| H10-3 display | watches each mode set; reports blank, tearing or wrong colour; pulls and reseats the cable, powers the monitor off and on, swaps DisplayPort and HDMI monitors; power-cycles if the board stops (an unpowered register read does) |
| H10-4 feel and budgets | drags and tiles 12 windows at 4K and 1080p; says whether pointer and typing feel right; leaves the board idle for the wakeup count |

## Exit: show

- QEMU: keyboard and pointer drive two client windows; prompt and lock swallow input no client can reach; compositor restart brings windows back; a hung client and a missing layout provider cost no frames.
- Board: the desk at the monitor's preferred mode through linlon, confined by the display SMMU; a provoked DMA outside an attach faults and is reported; hotplug recovers.
- Lock survives a compositor restart and a reboot.
- Reload a compositor module in place with its lamp showing (decision 18).
- `compose.cpu_1080p` recorded, and a 4K figure.

## Risks and unknowns

- Display bring-up: register reads of an unpowered block stop the machine; the display SMMU is off at entry and its power domain is unknown (kernel §3.7). Each wrong guess costs a person a power cycle.
- 4K on the CPU is memory-bandwidth bound (desktop §6); 4 ms may not hold.
- AML and SCMI paths for clocks are partly wrong on Sky1 (drivers §6.1).
- README lists power and clocks under M12, but USB, DisplayPort and the display engine need them here. This HLD takes the claim mechanism; M12 keeps policy.
- LTR text only; the run-based API is the only provision for bidi.

## Questions

None. desktop §7 recommendations are taken as standing.
