# D225. Restart and Shut down close the windows first, one at a time, and Deskbar does it (2026-12-23, decided by the owner; built; amends D114)

Restart and Shut down in Deskbar's menu ended every app at once, with what
it held unsaved. The interface rules (`docs/design/hig.md`, G2) want each
app asked, each document asked about once, and a way to cancel.

## Decided

- **Deskbar asks the windows to close**, the topmost first, and asks the
  machine when none is left. Close is what a close box sends, so an app has
  one question to ask and one place to ask it. The launcher knows no
  windows, and Radharc has no reason to know of a restart.
- **One at a time, in sight.** Two apps' questions at once would be two
  things to read, and one on another workspace would never be seen.
- **No "are you sure".** With no window open the machine goes at once.
- **No time limit.** A hung app and one with a question look the same from
  outside. Deskbar names the window it waits for and offers Restart now and
  Cancel; the user can see which it is.
- **Only the menu's.** power(8)'s critical trip, a cpu(8) session's
  `reboot` and `vx update` go at once, as before.
- **A terminal with a command running asks**, at its close box too: a
  command is unsaved work. A command is anything in the window's job but
  the `rc` it started with.

## The question is Kit's

An app says what closing would lose (`closingLoses`), and Kit asks. The
words and the order can't differ from app to app, and every way of closing
a window asks the same thing.

## Accepted for now

Cancel in an app's question doesn't cancel the restart: Deskbar isn't told,
and goes on waiting, so the user cancels there as well. The window protocol
needs an answer to a close, which is for after the merge of `athanor`,
which changes it.

The console's window never closes, and nothing in the window list says so:
Deskbar knows it by its title and by its naming no app. A window should be
able to say that it stays, in the same change to the protocol.

## Pages

deskbar(4), launcher(8), terminal(1) and kit(2) changed with the code.
