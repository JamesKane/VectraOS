# D234. Tracker's file operations can be taken back (2026-12-25, decided by the owner; built)

A file moved, renamed or trashed by mistake in Tracker had no way back but by
hand (G9 in `docs/design/hig.md`). `Volume.restore` was there for the Trash,
but nothing called it.

## Decided

- **Undoing something that made a file moves it to the Trash.** Undo never
  deletes, whatever has been put in the folder or copy since. There is no
  Empty Trash yet, so an undone copy keeps its space.
- **Clean up can be undone; a drag of one icon isn't a step.** Clean up drops
  a whole arrangement at once. Single drags would push file operations down
  the history.
- **The Trash has Put back.** The history ends with Tracker, so it is the only
  way back for what was trashed before.
- **The fs protocol gets `move`, a rename that replaces nothing.** `rename`
  is POSIX's and replaces. Tracker looked first, but another program could
  take the name in between, and Undo adds more such moves.

## How

- **One history for all of Tracker's windows.** A paste changes two folders,
  a query's window trashes files of any, and a window may be closed since.
  Against it: Alt-Z can change a folder that isn't in view, so the menu names
  the operation and the status line says where it was.
- **It is UICore's `UndoStack`,** its values the operations. What Undo did may
  differ from what was asked (another name, some entries left), so the stack
  can be told what the change is now.
- **An entry is its node and its path together.** Undo moves it only if that
  node is still at that path, and never looks for it elsewhere.
- **A group is best effort.** There is no transaction over several moves, so
  all or nothing couldn't be promised. What failed is counted and forgotten.
- **A move back takes the next free name, a rename does not:** a rename to
  another name than the old one takes nothing back.
- **An entry has its origin before it goes to the Trash,** so nothing is ever
  there without one, and it loses it when it leaves by any way.
