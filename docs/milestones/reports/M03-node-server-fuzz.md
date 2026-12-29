# Fuzz report: the Node server

M3 exit criterion "fuzz reports for ... the Node server" ([M03](../M03-system-layer.md)).
The decoder under it has [its own report](M03-wire-decoder-fuzz.md).

| | |
|---|---|
| Date | 2026-12-28 |
| Target | `tests/m3/node/fuzz_node.c` over `lib/node` (`tree.c`, `server.c`, `watch.c`, `client.c`) and `lib/wire` |
| Run | `tools/fuzz-node.sh 900`: libFuzzer (LLVM 23), ASan and UBSan, macOS arm64 host |
| Inputs | 64 seeds written by `test_fuzz.c`, up to 4,096 bytes |
| Executions | 3,208,876 in 901 s (about 3,560 a second; one input is up to 200 requests on a new tree) |
| Coverage | 1,446 edges, 8,611 features at the end; slowest input under 1 s; peak RSS 515 MB |
| Result | no crash, sanitizer report, hang or oracle failure |

**What is fed.** Two forms, chosen by the first byte: a script of batches over
all sixteen operations from three sessions (one read-only), with cancels,
streams becoming ready, events taken, the service changing its tree, sessions
ending, late mints and `memory` calls; or raw messages handed to the server as
requests. The input also sets which allocation fails, the sessions' reply room,
and whether the carriage or the tree looks after held calls.

**Oracle.** Every request is answered or held; a reply decodes, carries a result
of the right kind for each operation that ran, names the first that did not, and
fits its room; a handle and its marker agree; and the tree frees everything.

**Line coverage** of `lib/node` from the final corpus: `server.c` 96%, `tree.c`
90%, `watch.c` 98%, `client.c` 82%. Not reached: service-side calls the harness
does not make (`nodetree_set_attribute`, `set_rights`, `on_free`, `caller`,
`ready_node`), boolean and text attributes, several allocation failures, and
`attach_ring`. The host tests (`test_tree.c`, `test_held.c`) cover most of
these.

**Limits.** Not fuzzed: inputs above 4,096 bytes, the client's handling of
replies (the decoder's checks are what it has), a real carriage, and amd64
hosts.

`./vx test` runs the same target over fixed inputs (`test_fuzz.c`).
