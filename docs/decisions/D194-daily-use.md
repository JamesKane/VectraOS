# D194. Restart and Shut down are the launcher's `machine` tree, which tells the services and then asks devmgr's `/dev/reboot`; a held key repeats in Radharc, by Settings' delay and rate; a keyboard layout is a name kbdfs loads whole, which Radharc writes as `Keyboard:Layout` changes (2026-11-28, V6g's item 10)

The desktop had no way to restart or power off (deskbar(4)'s BUGS), a
held key didn't repeat, and the keyboard was a US one whatever the
user chose (radharc(4)'s BUGS). Settings already held
`Keyboard:RepeatDelay` and `Keyboard:RepeatRate` with nothing reading
them.

## The decision

- **Power: no new mechanism, one new capability.** The one place that
  resets or powers the machine off is devmgr's `/dev/reboot` (reboot(8)),
  and the one place that tells services the machine is going is the
  launcher's stop, which writes each service's manifest `shutdown` line,
  the last started first. A request is those two in order, without the
  stop's end: the launcher writes the `shutdown` lines, then the command
  to `/dev/reboot`. fs gets a `shutdown ctl sync` line (its `ctl` takes
  `sync`, which commits a group and answers once it is on the disk), so
  the volume is clean before devmgr quiesces the disk's driver. Nothing
  is killed first: what follows is a power cut with the volume committed.
  It is not a second path beside `userboot.shutdown=`: that is a boot
  test's, once the launcher has exited.
- **Who may ask is a manifest line.** `machine` gives a service the
  launcher's second tree at `/svc/machine`, whose `ctl` takes `reboot`
  and `poweroff`. `launcher` (kill, restart, start) doesn't carry it, so
  holding the right to end one service isn't the right to end the
  machine. Deskbar and cpu(8)'s server have it; the cpu server already
  could write `/dev/reboot`.
- **Repeat is Radharc's.** Radharc gives a window's ring the key
  events and has the focus and the settings. The ring's event already had
  `isRepeat`. kbdfs's `cons` doesn't repeat: it has no settings, and
  fs, which kbdfs serves a passphrase prompt to, starts after it, so it
  can't read /data. The repeat is a pure type (`KeyRepeat`) and a thread
  that waits on a counter with no deadline while no key is held, so an
  idle desktop has no wakeup from it.
- **A layout is kbdfs's keymap, named.** kbdfs's `layout` takes `us`,
  `uk` or `de` and loads that map whole; `kbmap` stays for edits. Radharc
  writes `layout` when `Keyboard:Layout` changes and reads `kbmap` back
  for its decoder's usages. A key event carries what it typed (kbdfs's
  `c`, with the modifiers) in `ax`, so a toolkit types the layout's
  character and keeps no keymap of its own. AltGr stops being Alt, since
  it is how a layout types.
- **Not done.** About; a confirmation before Restart and Shut down; dead
  keys and Alt's compose sequences; more layouts (a table, one function).
