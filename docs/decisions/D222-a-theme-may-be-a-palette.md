# D222. A theme may be a palette: shades of a role, bevels made from their surface, version 2 of the roles, and a check of what a surface says; four more themes ship (2026-12-23, accepted by the owner; extends D91, D109, D119)

The owner brought in the interface research done for another experimental
system (a human interface guide of 21 December and sixteen candidate
looks) and asked for its findings in our designs, mostly in the theme
engine and the themes. `docs/design/hig-research.md` goes through the
guide against what is here. This entry is what changed.

## What was missing

- **A theme of roles alone didn't work.** Platinum Indigo's gradients,
  patterns and some edges were written as colours in its parts, so a
  theme that inherited it and changed its roles kept warm grey buttons.
  `docs/theming.md` §4 promises exactly such a theme, Graphite.
- **A flat palette had no depth.** `bevel.light` and `bevel.dark` were one
  pair for the whole theme, right on the chrome and wrong on a coloured
  title or a dark well.
- **`version=` was read by nothing.**
- **The floor judged text and edges, not what a surface says.** Nothing
  asked that a focused window look different from one behind. Platinum
  Indigo's yellow and grey tabs are nearly the same grey: told apart by
  hue, and otherwise only by how dark the title was.

## The decision

- **A shade is a colour.** `role+20` is 20% of the way to white and
  `role/20` to black, in sRGB, where colours are chosen (D109). A shade
  goes wherever a colour does, and before an alpha: `$accent/30@20`.
- **`bevelcolors=auto`** makes a part's bevel from the surface the part
  fills, 40% to white and 45% to black, or from the chrome if it fills
  none. `bevelcolors=LIGHT,DARK` gives the two. Without it a bevel is the
  theme's `bevel.light` and `bevel.dark`, as before, and the base makes
  those from the chrome. `ThemeMaterial`'s `a` and `b`, zero for a bevel
  until now, carry the two (zero: the theme's); the wire's layout is the
  same.
- **Version 2 of the roles** adds `face` (a control's), `link`, `title`,
  `ink.on-title`, `title.behind`, `ink.on-title-behind`, `border.focused`
  and `border.behind`. The base makes each from a role of version 1, so
  an older theme still resolves. A file that says a newer version than
  the system's is refused at that line.
- **The check reads what a surface says,** by luminance, so that it holds
  in greys: a focused window differs from one behind in two ways or more;
  whatever is pressed or typed in has an edge at rest, 3:1; a bevel's
  light and dark are 1.5:1 apart; a window's boxes show their marks, 3:1;
  the focus ring is drawn, 3:1; text is 4.5:1 on both ends of a gradient
  and both colours of a pattern; `ink.disabled` is 2:1 or more. The 1.25:1
  that counts as a difference between two windows, the 1.5:1 and the 2:1
  are ours. WCAG sets no number for them.
- **Four themes join the two.** Each is there for what it shows a theme's
  author (`docs/theming.md` §4): Graphite (roles only), Nocturne (dark,
  focus as light), Workstation (all bevel, two pixels) and Cassette (one
  phosphor, no bevels). The image takes every file of `ui/theme/themes`.

## What changed in the two themes

- **Platinum Indigo** looks as it did but for the boxes of a window
  behind, which are flat with dim marks (the second cue), the ink of a
  dangerous button, darker for the gradient under it, and gradients that
  are now shades, a step or two off the colours they replace. In high
  contrast the workspace buttons and progress bars are flat.
- **Neon Tab** keeps its look; `ink.disabled` was 1.2:1 and is readable,
  and a slider's knob has an edge.

## What it costs

- The floor is for the themes we ship. On a device it refuses nothing
  (D223): what falls short is listed.
- A bevel made from a coloured surface can't be told from the theme's by
  a program that reads the resolved theme and ignores `a` and `b`; such a
  program draws the theme's pair, as it did.

## Not in this change

- **Palette import** (base16 and others). Shades make it possible: an
  imported palette is a file of roles. It is host tool work, not begun
  (D223 orders it).
- **A spelling of its own for "lighter".** `lighten(role, 20)` reads
  better alone, but the format has no other functions and `@` already
  sets the pattern.
