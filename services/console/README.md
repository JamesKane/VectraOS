# The console

`bin/console`: the system log on the screen, and in a window of Radharc's
once it has taken the screen (console(4)).

It reads the kernel's log ring, which its manifest's `debuglog` grants, and
draws it, and what is written to its `write` leaf, as a grid of text;
`screen` reads the grid back, and `kprint` is the log as text (log(1)).
log-test reads `kprint` on two connections, and desktop-test finds a line it
logged on `screen`. `tests/native` judges where the log is drawn: on the
framebuffer with no Radharc, and the hand-over to Radharc and back.

`services/console/lib` (tier 0) is the text grid and renderer, in the desktop's
colors. Its font is Spleen (third-party data, `data/fonts/spleen`, with
PROVENANCE.md); after changing the data, regenerate and commit:

    .build/debug/fontgen services/console/lib/generated/Spleen.swift data/fonts/spleen

`services/console/tests` fails if the committed table doesn't match the data.
