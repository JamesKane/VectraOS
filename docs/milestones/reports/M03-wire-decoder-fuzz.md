# Fuzz report: the wire decoder

M3 exit criterion "fuzz reports for the decoder" ([M03](../M03-system-layer.md)).
The Node server and ELF note parser reports are not part of this one.

| | |
|---|---|
| Date | 2026-12-28 |
| Target | `tests/m3/wire/fuzz_wire.c` over `lib/wire` (`codec.c`, `rpc.c`) |
| Run | `tools/fuzz-wire.sh 900`: libFuzzer (LLVM 23), ASan and UBSan, macOS arm64 host |
| Inputs | 10 valid seeds written by `test_fuzz.c`, up to 4,096 bytes, 0 to 3 handles |
| Executions | 506,505,933 in 901 s (about 562,000 a second) |
| Coverage | 251 edges, 682 features at the end; slowest input under 1 s; peak RSS 627 MB |
| Result | no crash, sanitizer report, hang or oracle failure |

**What is fed.** The first byte picks the body: a struct with every type, a
request and a reply with handles, an event, the Node batch request and reply,
`attach_ring`, `changed`, a request through `wire_dispatch`, or an error reply.

**Oracle.** Besides memory safety (the message is in an allocation of exactly its
size): a body that decodes must encode again to the same bytes and handle count,
so nothing outside the canonical form is accepted.

**Line coverage of `codec.c`** from the final corpus: 91%. The lines not reached
are the encoder's refusals (a decoded value cannot cause them; `test_wire.c`
does), `wire_error_text`, and two returns the harness cannot reach.

**Limits.** Not fuzzed: inputs above 4,096 bytes (the 65,536 limit is tested by
`test_wire.c`), `wire_event_dispatch` and the client's reply checks (both use the
same decoder), and the carriage, which does not exist yet.

`./vx test` runs the same target over 200,000 fixed mutations of the seeds.
