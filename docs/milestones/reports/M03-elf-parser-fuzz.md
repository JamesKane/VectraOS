# M3 fuzz report: the ELF image and note parser

Exit criterion of [M3](../M03-system-layer.md). Date: 2026-12-28.

## What is fuzzed

Everything `ld` and the launcher read of an untrusted file: `elf_image_open`
(headers, notes, dynamic section, symbols, hash table, relocations) with every
accessor on what it accepts, and `elf_open`, `elf_load`, `elf_tls`,
`elf_check_symbols`. Harness: `lib/elf/test_dynamic.c`. Each input is copied to
a buffer of its own size, so a read past the end is reported.

## Runs

| Run | How | Inputs | Result |
|---|---|---|---|
| in `./vx test` | mutations of a synthetic image, fixed seed, ASan and UBSan | 100,000 | no findings |
| the same, longer | `VX_FUZZ_ROUNDS=3000000` | 3,000,000 | no findings |
| coverage-guided | libFuzzer, ASan and UBSan, 1201 s, macOS arm64 host, LLVM 23; seeded with the built programs, libraries and `ld` of both arches, debug sections stripped | 20,053,815 | no crash, no sanitizer report, no timeout |

The libFuzzer corpus (470 inputs) covers every line of `lib/elf/dynamic.c` (479
of 479; 478 of 482 branches). In `lib/elf/elf.c` only `elf_error_text` is not
reached.

## To repeat

The command is at the head of `lib/elf/test_dynamic.c`.

## Not covered

- The loader's own logic over several images (`lib/ld/load.c`): it has no host
  harness. It is tested in QEMU by `tests/m3`, with damaged images.
- `lib/elf` was not fuzzed on amd64 hosts.
