# The interface research, against this system

On 2026-12-23 the owner brought in the interface research done for
another experimental system, KaOS, a BeOS workalike: a survey, a guide of
numbered rules (`H-4.9`), and sixteen candidate looks. It is BSD-2-Clause
and lives outside this repository. This page says what each finding that
touches themes means here, what was taken (D222), and what is left.

The earlier audit, [hig-audit.md](hig-audit.md), measured the desktop
against Be's and Haiku's own guides. This one is about what a theme may
say and must not take away.

## Themes, rule by rule

| Rule | Asks | Here |
|---|---|---|
| H-4.9 | a focused window differs by more than hue, in two ways | **Taken.** The check counts the ways, by luminance. Platinum Indigo had one |
| H-6.8 | no theme removes the focus ring | **Taken.** Checked: drawn, and 3:1 |
| H-7.5 | scroll bars are there at rest | **Taken in part.** The thumb must have an edge; no theme can hide a bar, since the kit draws it |
| H-8.1, H-8.8 | a signifier at rest; no bare text buttons | **Taken.** Checked for every control that is pressed or typed in |
| H-8.2 | raised, entry, flat, recessed and pressed told apart in greys | **Taken in part.** A bevel's two shades are checked. That a theme draws the five differently is not |
| H-8.3 | dimmed ink still readable | **Taken.** 2:1, our number |
| H-15.1 | a theme can't change structure | Already so: a theme names colours, lengths and materials of fixed parts, and one that doesn't resolve is refused |
| H-15.2 | a theme is data | Already so (D91) |
| H-15.3 | the user's theme reaches every program | Already so for programs of the kit (D119) |
| H-15.4 | per program, too | An app rule's layer exists in the resolver; nothing sets one yet (roadmap) |
| H-15.7 | programs draw from roles | Already so (D109). `link` was missing and is now a role |
| H-15.8 | 4.5:1 everywhere, over translucency too | **Taken.** Extended to gradients, patterns, titles and links. Nothing is translucent under text |
| H-15.9, H-15.10 | differences by luminance, never colour alone | **Taken** for focus and edges. The lamps are only checked to be different colours |
| H-15.11 to H-15.13 | a signature; richness means something; no fake leather | What the four new themes were chosen by: each has one signature, on the focused window |
| H-15.15 | shipped themes don't recreate Be's look | **Open.** D24 chose the look after Be's, and D199 took Haiku's frame. [hig.md](hig.md) reopens both |
| H-15.16 | a versioned schema with borders and a terminal palette | **Taken.** Version 2; the sixteen terminal colours were there |
| H-15.17 | import base16, Catppuccin, iTerm2 | **Planned** (D223). Such a palette is a file of roles |
| H-15.18 | depth made from each surface where a theme gives none | **Taken.** `bevelcolors=auto` |
| H-15.19 | blur, translucency and motion each a switch | Left. There is no blur or motion to switch; glow goes with high contrast |
| H-15.20 | a theme package: icons, pointers, sounds, all of the look | **Required by the owner** (D223). A theme or a package's theme file on the volume works; fonts, backdrop, icons and the rest follow in D223's order |
| H-15.21 | a symbol set by name | **Planned,** as a part of a package (D223). The marks are drawn by the kit now |
| H-8.10 | six radio buttons at most | **Taken** for themes: six ship. "Size of the interface" has eight and should be a pop-up; both are in two columns for now |
| H-9.7 | a density step for each screen | Left. A `density` knob is sketched in theming.md §13.1 |

## The candidate looks

| Candidate | Here |
|---|---|
| Graphite Amber | **Graphite**, over Platinum Indigo's parts. Its amber boxes are the signature |
| Nocturne | **Nocturne** |
| The CDE one | **Workstation** |
| The amber terminal one | **Cassette** |
| The others | Not taken. A theme should show its author something the rest don't, and the list stops at six |

The faces are the ones already in `data/fonts`. The research's CDE palette
is its author's approximation, not taken from CDE's files, and Workstation's
started from it.

## Behaviour

What the research says of windows, menus, keys, dialogs and settings, and
where the desktop falls short of it, is in [hig.md](hig.md).
