# D236. The Trash is emptied only when asked, and asks (2026-12-25, decided by the owner; built)

Undo moves what an operation made to the Trash (D234), and nothing in Tracker
could take it out for good. This is the first thing there that deletes.

## Decided

- **The selection can be deleted, not only the whole Trash,** by Delete… in
  the Trash's window. It has no key, and Delete the key does nothing there, so
  no key ever destroys a file.
- **Undo and Redo forget what was deleted, at once.** The menu doesn't offer
  what can't be done. Steps about other files stay.
- **The question speaks of snapshots when the volume has any.** People empty
  the Trash to free space or to be rid of something, and a snapshot defeats
  both without a word.
- **Nothing is deleted by itself.** The date an entry was trashed is kept
  (`Tracker:Trashed`) and shown, so it can be sorted by, and emptying by age
  stays possible.

## How

- **It asks every time,** through the kit's alert, whose answer that destroys
  is set apart. A script that runs the action gets the question too.
- **What is deleted is what was asked about:** each entry by its node and its
  path, as Undo knows one. The desktop's Empty Trash… opens the window first,
  so what goes can be seen, and because the desktop has no status line.
- **Removal is by path below the Trash,** never by a channel kept to a file:
  one that is moved out meanwhile isn't found, and lives.
- **It runs on a thread of its own,** since the fs service removes one entry a
  call and a folder only once it is empty. It counts and can be stopped, and
  has no bar: a total would need a second walk.
- **A folder loses its origin before the first thing in it goes,** so half of
  one is never put back as if whole. For the same reason there is no Undo
  while something is being deleted.
- **The Trash itself stays:** `Volume.move` refuses it. It could be renamed
  before, and then nothing knew it for the Trash.
