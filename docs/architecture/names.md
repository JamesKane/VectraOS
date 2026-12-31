# Names, ports and numbers

One place for names that two pages share. Unmarked values are proposed. None is
a compatibility promise before a feature freeze (decision 30).

| Thing | Value |
|---|---|
| product prefix (ESP directory, loader directory, prologues) | `vectra` |
| ESP | `\EFI\vectra\` (loader), `\vectra\{a,b}\`, `\vectra\node\`, `\vectra\store\` ([platform §3.1](../design/platform.md)) |
| slot record partition type | `00CFD01E-5B09-4E7E-B234-E29CF89B1319` ([platform §3.2](../design/platform.md)) |
| boot stage, in each slot | `boot.efi` ([platform §4.1](../design/platform.md)) |
| gate port and prologue | 17019, `vectra gate 1` ([services §3.3](../design/services.md)) |
| plain 9P port (off by default) | 564 |
| unlock port (deferred) | 17021, the original's `keyd` port |
| ring header magic, log ring format | `VRNG` 0x474E5256, 0x4C4F4701 ([kernel](../design/kernel.md)) |
| first user process / first service | userboot / launcher |
| 9P extension version string | `9P2000.vx` |
