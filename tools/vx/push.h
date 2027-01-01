// SPDX-License-Identifier: BSD-2-Clause
// `vx push`, `vx run` and `vx warmboot` (M05-2, remote loop R10): the
// operations that carry the host's files.
#pragma once

// -1: argv[0] is not one of them.
int push_command(int argc, char **argv);
