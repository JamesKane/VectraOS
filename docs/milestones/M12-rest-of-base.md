# M12: Rest of the base (high-level design)

## Goal

Everything else in [scope](../architecture/scope.md) "In RC1": sound, removable
storage, power and thermal policy, clocks and RTC, time, `/proc` and crash
records, and the board test that checks them.

## Scope

| In | Out |
|---|---|
| HD Audio driver and codec, audio service ([drivers](../design/drivers.md) §3.10 Audio, §6.3; [services](../design/services.md) §3.13) | capture streams beyond the class path, USB audio |
| USB mass storage, SD, removable media, `fatfs` for them ([storage](../design/storage.md) §4.7, §4.9) | exFAT, FAT format and repair |
| power service: thermal zones, CPPC, power-off (services §3.12); remaining provider and small-device drivers (drivers §3.11, §6.7): thermal, PMIC, Type-C, I2C, SPI, GPIO as needed | suspend, frequency policy beyond §3.12 |
| RTC driver, `time` service, SNTP (services §3.7, Q7) | |
| `/proc`, crash records, kernel panic record stored (services §3.11) | stop/resume, debugger |
| `board-test` (services §3.14) | GPU, NPU, VPU checks |

## Needs

| From | What |
|---|---|
| M3, M5 | supervision, log, remote set. The remote set already needs `/proc` and the log ([platform](../design/platform.md) §7.1): M3/M5 deliver that minimum; this milestone completes `/proc` |
| M9 | volume for `/data/crash` and audio volume; block contract |
| M10 | USB bus library, provider claims, input |
| M11 | settings, deskbar gauges, preferences |

## Parts and how they fit

| Part | Order | Why there |
|---|---|---|
| power and thermal | 1 | the board has run without a policy since M6; heat affects every later session and measurement |
| `/proc`, crash records | 2 | debugging aid for the rest |
| RTC and time | 3 | small; crash records and logs want true time |
| USB storage, SD, `fatfs`, media change | 4 | reuses block helper and USB library |
| HD Audio and audio | 5 | most board-specific unknowns, all need ears |
| `board-test` | 6 | gathers the checks; M13 uses it |

Parts are independent after 1 and may be built in parallel. In QEMU: `intel-hda`,
`usb-storage`, `sdhci-pci` if an SD driver exists; thermal and CPPC use fakes.
amd64 builds throughout.

## Interfaces others rely on

| Interface | Users |
|---|---|
| `/svc/audio` streams, `volume`, `status` | apps, preferences, deskbar |
| `/svc/power/status`; orderly power-off path | deskbar, launcher shutdown |
| `/svc/time` and step notice | deskbar clock, logs |
| `/proc` columns and grant scopes `own`/`all` | rc commands, deskbar, remote `status` |
| crash record files and attributes | tracker queries, `vx`, M13 triage |
| `board-test` verdict line | M13 acceptance |

## Findings to close

F-drivers-02 (supply ordering as used here), -07, -11, -14, -19, -33, -34, -35, -36, -49 (drop);
F-services-20, -31, -37, -38, -39, -40, -41, -42, -43, -44, -45;
F-platform-16; F-kernel-14; F-storage-29 (removable half).
(F-drivers-45 is K1 only: not carried.)

## Low-level designs

| Id | Title | Must settle | Reviewer |
|---|---|---|---|
| M12-1 | Audio stream and mixer | cyclic buffer and Counter clock, zero-after-consume, stream rings and wakeups, mix thread priority and budget, device loss, DMA from a fixed carve-out through an unconfined Stream | Fable: shared-memory concurrency and memory safety |
| M12-2 | `/proc` and crash records | what the fault handler reads from another domain and when, grant scopes, record retention with no volume, kernel record hand-over | Fable: isolation |
| M12-3 | Power and thermal | step machine per thermal domain, unreadable-zone rule, voltage and clock order, which capability reaches which register, power-off sequence | Opus: one service, one owner, restarts at highest and re-reads |

Storage drivers, `fatfs`, RTC and `board-test` need no LLD: contracts and state
machines are already written.

## Hardware sessions

| Session | The person |
|---|---|
| H12-1 power and thermal | runs a load `vx` starts; listens to the fan, feels nothing is overheating; watches the test-zone power-off and powers on again |
| H12-2 storage | inserts and removes a USB stick and a microSD card when told, including during a write; reinserts the card after a warm boot; checks the stick on another machine |
| H12-3 audio | listens: tone, left and right, two streams mixed, silence with no buzz when an app stalls; plugs and unplugs the jack; leaves 60 s of play for `audio.late` |
| H12-4 time and crashes | powers the board off for a few minutes and checks the clock; triggers a kernel panic test and power-cycles if it halts |
| H12-5 full run | one `board-test` run, answering its look and listen checks |

## Exit: show

- QEMU: audio mixed and checked from the captured output; USB stick hot-plug; a crashed program leaves a record readable over a session with and without a volume.
- Board: `board-test` passes with every expected check run; clean sound; thermal step-down and orderly power-off with test zones; time right after power-off.
- `audio.late`, `crash.record_time`, `services.rss` recorded.

## Risks and unknowns

- HD Audio DMA works only from a 2 MiB carve-out, cause unknown (drivers §6.3).
- Thermal reading goes through firmware SCMI with known gaps (drivers §6.1).
- Panic records are expected to be lost on the board (services §3.11).
- A thermal policy this late is a risk to the board; move it to M6/M7 if load tests run hot.

## Questions

| # | Question | Recommendation |
|---|---|---|
| Q1 | [scope](../architecture/scope.md) lists SD, but drivers §6.2 says the 6 Plus microSD slot is a USB card reader. Is an SDHCI driver needed for RC1? | No: the card slot through USB storage satisfies "SD"; keep SDHCI out until a board needs it |
