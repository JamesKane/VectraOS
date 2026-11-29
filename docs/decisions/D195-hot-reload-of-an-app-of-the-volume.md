# D195. Hot reload of an app of the volume: the manifest's `hot [DIR]` gives the app `/svc/hot`, a tree of the launcher's whose files are the images in `apps/NAME/DIR` made runnable by the launcher, so the app's HotHost links them with no right of its own to make memory run (2026-11-28, V6g item 13; the owner's choice)

Amends D188 and touches D92 and D122. D188 left hot reload out of an app of the
volume: a manifest there may not say `reload`, which gives a program the
launcher's VMEX range, the right to make any memory it holds run. HotHost
(hotreload(2)) needs that right to make each new image runnable. The owner
chose (2026-11-28) that the launcher makes the images runnable, as it does the
app's program at `start`, and the app holds no VMEX.

## What it is

- **`hot [DIR]`** in a manifest of the volume (`DIR` one name, `hot` by default),
  beside `reload`, which stays refused. An app that says it has `/svc/hot`.
- **`/svc/hot` is a Node tree of the launcher's**, one per app, served by a
  dispatcher and thread of its own as the launcher's control tree is. Its files
  are those of `apps/NAME/DIR` on the volume that are marked
  `Program:Executable` (D188's mark, the same rule), each as memory the launcher
  made runnable: a copy of the file's bytes made runnable with the VMEX range
  it already holds for `start`. No new right, no new holder, no kernel change,
  and fs's protocol is as it was.
- **The tree follows the directory.** Its root has a `refresh` (Node's hook for
  a directory whose entries come and go): before each walk into it and each
  listing, the launcher lists the directory, and for each marked file whose qid,
  size or time changed it makes a new runnable copy and replaces the node's
  memory (`setMemory`, which now takes `executable`), which gives the node a
  new version for the app's change check. A file removed or unmarked leaves the
  tree. A name ending `.new` isn't offered: a build being written.
- **The app's side is HotHost's, unchanged in contract.** The state block, the
  hash, `hot_migrate`, the 50 ms look at the image's file, old copies never
  unloaded: all as in hotreload(2). With no VMEX in its startup, HotHost reads
  the image as memory that already runs (`memory(executable: true)`, which a
  tree gives only for a node the launcher made so) and links it
  (`DynamicLinker.openRunnable`: the same link as a fresh copy, without the
  copy and the replace). The image is the app's path `/svc/hot/NAME`: the
  stat it compares is the launcher's tree's, so the app needs no mount of the
  volume to be reloaded.
- **`vx reload NODE IMAGE /data/apps/NAME/DIR/IMAGE`** is the push. For a
  target under `/data/apps/` it makes the directory, and marks the new build
  before the rename that puts it in place, so it is never offered unmarked.

## What the app can and can't do

It can make runnable only what is in its own `DIR`, and only through the
launcher, which makes a copy of a file marked on the volume. That is what an
app can already do by writing a file there and having `install` and `start`
make it its program (D188: "installing an app is trusting it", and the mark is
a deliberate act, not an access control against whoever writes the volume). An
app that can write its own `DIR` and mark a file can have the launcher make it
run *inside its own process*; it could already write its own program and
reinstall it. It gets no memory it made itself made runnable: the bytes the
launcher copies are the file's, read through fs at that moment. It still
holds no VMEX, and `reload` stays refused in a manifest of the volume.

Rejected:
- **`reload` allowed for a volume app.** An app that can make any memory it
  holds runnable: what D188 kept out.
- **A call that makes a VMO the app gives runnable.** Same right, by proxy.

## Limits

- The launcher reads and copies a changed image: a few ms for a small one, a
  copy of the file (D188's cost at each start) for each reload, and the
  `refresh` lists the directory each 50 ms look.
- Only images in one directory, of an app on the volume, in an image that runs
  apps from it (`etc/launcher/apps`); a bootfs manifest that says `hot` fails.
- A tier 0 program: HotHost is Embedded Swift's (Hot).

## Not changed

The kernel, Zircon's rights, fs's protocol, the one wire format (D6), D188's
refusals (`reload` and the rest), and hotreload(2)'s contract for the app.
