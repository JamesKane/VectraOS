# How the desktop behaves

Draft, 2026-12-23, for the owner. This is VectraOS's own interface guide.
Until now the desktop's behaviour was measured against Be's and Haiku's
([hig-audit.md](hig-audit.md)) and took their answers. The interface
research the owner brought in compared Be, Haiku, the Mac, Windows,
GNOME 2, OpenStep and the Amiga, and argues against copying any one of
them. This page takes its positions, says where the desktop falls short of
them, and in what order to close the gap. The themes' part is done (D222,
[hig-research.md](hig-research.md)). Rule numbers (`H-10.7`) are the
research's.

Nothing here is built. The gaps were read from the code and the manual at
main f412b7a7, not from a running desktop.

## Positions

1. **Every command is in a menu.** Keys, right clicks, drags and gestures
   are faster ways to a command that a menu also has and prints the key of.
2. **Nothing the user did not cause takes their input,** and activating a
   window never does anything in it.
3. **Return never presses a button.** Escape is Cancel. A key pressed out
   of habit must not answer a question.
4. **The action comes first, the way out last.** The positive choice is at
   the left, Cancel at the right, and a destructive one apart from both.
5. **A setting can be tried.** Use for now, Save to keep, Cancel to have
   everything as it was.
6. **Things stay where they are.** Items dim, never vanish; labels do not
   change; windows reopen where they were.
7. **The keyboard reaches everything,** and says so on screen.
8. **The user owns the presentation:** theme, title bar or tab, menu bar
   in the window or at the top of the screen, density.
   An app has no say, and a theme package reaches all of it (D223).
9. **Search shows where a thing is.** It never replaces the map.

Positions 3, 4 and 5 are the owner's decision (D224).

Where these agree with Be or Haiku, that is because every desktop agreed.

## What we took from Be and Haiku, and should not keep

| Taken | From | Instead |
|---|---|---|
| Return answers with the ringed default | D199, Haiku's alerts | Return does nothing on a button; Space presses the focused one (H-10.7). Done, in the kit and the trusted prompt |
| Deny first, at the left | D111's prompt | the positive choice left, the way out right (H-10.1). Done |
| Settings written at once, with Defaults and Revert | D115, Be's preference apps | Save, Use, Cancel, with a live preview (H-11.6 to H-11.8). Done |
| A window is minimised by a double click on its tab, and nothing says so | Be | a window menu that lists every window command with its key (H-4.15), and a visible minimise box |
| A tab, and only a tab | D24, D199 | a title bar or a tab, the user's choice, in every theme (H-4.6) |
| Nested squares for close and zoom | D199, Haiku's decorator | marks that say what they do: a cross, a framed box, a bar (H-4.8) |
| The menu bar in each window, and only there | Be | in the window or at the top of the screen, the user's choice, for every app (H-5.3, H-5.4) |
| The menus an app happens to have | Tracker's from Be's | one standard set, in one order (H-5.6, H-5.7) |

Kept, because the shared habit outweighs the argument: the names File and
Delete, Undo first in Edit, the letters of the common shortcuts, sticky
menus, check boxes rather than switches, a
preference app for each area, and overlapping windows by default.

## The gaps

### Things that can hurt the user

| # | Now | Should be |
|---|---|---|
| G1 | **A click in a window behind acts in it.** Radharc focuses the window, then delivers the same press (`pointerToWindow` after `scene.button`, `services/radharc/Main.swift`), so clicking to activate can press Revoke | The first click only activates. Deskbar, the desktop and popups still take it (H-4.18) |
| G2 | **Restart and Shut down ask nothing** and lose unsaved work (deskbar(4), BUGS) | Apps are asked to close, each unsaved document is asked about once, and the question can be cancelled (H-10.16) |
| G3 | Done: the kit has an alert (uicore(2), kit(2)). No app asks with it yet | An alert in the kit, laid out by position 4: a title naming the app, a verb on each button, a destructive choice set apart, Escape for Cancel (H-10.1 to H-10.13) |
| G4 | The trusted prompt opens over whatever the user is typing in and takes the keyboard. A half-second hold is its only guard | Return answers nothing (done). The prompt takes keys only once the user has clicked in it or gone to it with the system key, unless their own last action raised it (H-10.10) |
| G5 | Done: a size of the interface, or a theme the user installed, is on trial until it is confirmed (preferences(4)) | It goes back by itself unless confirmed, and Escape does it at once (H-11.9) |

### Commands with no menu

| # | Now | Should be |
|---|---|---|
| G6 | Hide, zoom, send to a workspace, tile and swap are gestures or Super chords. No menu lists them | The window menu, on a right click of the title or by key (H-4.15) |
| G7 | Terminal, Guide and the preference apps have no menu bar. Terminal's Cut, Paste, Snarf and Send are only on a right click and have no keys | Every window with commands has a menu bar (H-5.2, H-5.20) |
| G8 | Inspector's, About's and the query window's first menus are called Inspector, About and Query | File, Edit, Search, View, the app's own, Settings, Help, in that order (H-5.6) |
| G9 | Tracker's bar shows Open, Rename and Move to Trash as usable with nothing selected, marks no view as the current one, and has no Undo for a file operation | Dimmed when they can't act (H-5.10); the current view marked (H-5.9); Undo for move, rename and trash |
| G10 | No Help menu, and no search of an app's commands | Help is last, and its first item searches the menus and shows where each command lives (H-18.2) |

### Where the menu bar is

| # | Now | Should be |
|---|---|---|
| G19 | The kit draws every menu bar inside its window, and nothing else can | A setting puts it in each window or at the top of the screen. An app declares its menus once, as it does now, and can't tell which was chosen |

It is one mechanism: the same declared menus, keys and search, drawn in one
of two places. At the top of the screen, the bar shows the focused window's
menus, stays put while windows change, and holds only menus: Deskbar keeps
the status items (H-3.11a). The kit can no longer count on the bar's height
in a layout, and Radharc keeps the strip free of windows, as it does
Deskbar's place when a window zooms.

### Keyboard

| # | Now | Should be |
|---|---|---|
| G11 | **App shortcuts are on Control, which a terminal must pass on.** So Copy is Control-C in Tracker and has no key at all in Terminal | App shortcuts on Command, which is Alt on a PC keyboard; Control for control characters; Super for the system, as chords(4) has it (H-6.1, H-6.2) |
| G12 | No key opens the menu bar or a context menu; no trigger letters in menus | Command-Escape or the Menu key, Shift with it for the context menu; letters underlined while the keyboard drives (H-5.17, H-5.23, H-6.12) |
| G13 | Tab stops at every radio button | A group is one stop, with arrows inside it (H-6.7) |
| G14 | F2 is Rename, Control-T is Move to Trash | Function keys are the user's (H-6.14); Delete is the usual key for the Trash |

### Places

| # | Now | Should be |
|---|---|---|
| G15 | Preferences are a submenu of names. There is no overview | One window shows every pane, grouped by task. Typing dims the ones that don't match. Each still opens in its own window (H-11.2 to H-11.4) |
| G16 | Deskbar is fixed in the top right corner. Nothing can be pinned to it, and a window can't ask for attention | Any corner or edge, pinned apps, and a mark on an app that wants the user (H-3.8, H-3.9, H-4.19) |
| G17 | A window can be tiled only by making its workspace `tile` | In `space`, halves, thirds and quarters from the window menu and at the screen's edges (H-4.20). `tile` stays as D116 has it |
| G18 | One density | Standard or comfort, for each output (H-9.7) |

Not judged here: documents and versions, error wording, scripting, file
panels, and accessibility past the keyboard. They need the apps of V11
and later, or a page of their own.

## Where I would not follow the research

- **Its tie-break,** the Amiga's convention wherever the guides disagree,
  is a rule for deciding, not evidence. Positions 3, 4 and 5 rest on it,
  and the survey found no study that settles button order or the settings
  buttons. The owner took them as a choice (D224).
- **Command on Alt** collides with Alt as a terminal's Meta. A terminal
  needs a setting for that.
- **Settings for one session (Use)** don't live off the volume, as they did
  on the Amiga: they are marked with the boot they are for (D224).

## Order

1. **Safety:** G1, G2, G3, and the prompt's Return and button order (G4).
   G3, which G2 needs, is built.
2. **Menus:** the standard set, the window menu, and the bar's place (G6
   to G10, G19). The kit
   supplies the standard commands, so that an app gets them by naming them.
3. **Keys:** G11 to G14, all at once, since moving the shortcuts twice
   would be worse than either choice.
4. **The frame:** title bar or tab, and the marks (positions 1 and 8).
   This reopens D24 and D199, and with them how much of Be's look the
   default theme should keep.
5. **Settings:** the overview. Save, Use, Cancel and G5 are built.
6. **Deskbar, edge tiling and density:** G16 to G18.

Items 1 to 3 change Radharc, whose protocol the `athanor` branch also
changes, so they land after that merge or are written against it.
