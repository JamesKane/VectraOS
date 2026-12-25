# D223. Theme packages: whose machine it is can change all of its look, by copying one thing (2026-12-23, accepted by the owner; extends D91, D108, D222; takes up D133)

The interface research asks for theme packages (H-15.20). The first
reading of it here put them off, and the owner overruled that: packages
are what give an owner control over their machine. Six themes chosen by
us are not that. This entry says what a package is and what of it works
now.

## What stood in the way

- Radharc read `/lib/theme` from the boot image alone, so a new theme
  meant a new image.
- `Appearance:Theme` was one of a fixed list: a theme that was installed
  could not be chosen.
- Radharc refused a theme under the legibility floor. The owner had chosen
  otherwise in D133 (2026-10-25), which was never built, and D222 made
  the floor stricter.

## The decision

- **A package is a directory of data,** as an app on the volume is:
  `/data/lib/theme/NAME/`. Copying it there installs it and removing it
  leaves nothing. A theme that is only its file may be that file alone,
  `/data/lib/theme/NAME`.

  | In it | What it is |
  |---|---|
  | `theme` | the theme file (theme(6)), the one part it must have |
  | `fonts/` | OpenType faces its typefaces name |
  | `icons/` | icon files (icon(6)), each taking the place of the system's of that name |
  | `pointers/` | the pointer's shapes, as icon files with a hot spot |
  | `symbols/` | the marks in window boxes and controls, as icon files |
  | `backdrop` | the desk's picture |
  | `sounds/` | the system's sounds |
  | `boot` | the picture shown while the machine starts |

  A part that is missing is the parent theme's, then the system's, as
  `inherits=` has it for roles.
- **It is shared as one file.** That file is the directory in bootfs's
  format (bootfs(6)), which we already write and read, so no archive
  format is added.
- **Nothing in it runs** (D4, D91). Each part is read by a first-party
  parser that treats it as hostile: bounded, refused whole if malformed.
  A part that is refused is left out and the rest is used.
- **No theme is refused for how it looks.** Radharc draws whatever
  resolves and lists where it falls under the floor (`theme/active`'s
  `finding` lines), so that Appearance can say so. `vx theme check` still
  fails a theme that we ship.
- **High contrast is the way back,** always legible: where a theme's own
  falls under the floor, the base theme's is drawn.
- **A name of the user's wins** over a shipped one (D133).
- **One thing is not a theme's:** the trusted prompt and the unlock
  question keep colours of their own (D111, D118). That protects the
  owner's control, since a theme that could draw the prompt could forge
  it. What is around them may be the package's.

## Built with this entry

- Radharc reads the user's themes and packages' `theme` files, follows the
  folder, and draws the one in force anew when it is written. A broken one
  leaves the screen as it was.
- Appearance offers every theme installed, and scrolls past twelve.
- The floor is said and not enforced, with high contrast as above.

D133 had the user's folder in a union at `/lib/theme`. It is read at its
own path on the volume instead, because a union is made when Radharc
starts, and the folder may not be there yet.

## Fonts

- **Radharc serves a theme's faces, beside the theme.** The faces of the
  theme in force are files of memory in the theme tree's `fonts/`, which
  every program with a window can read already. D133 had a union mounted
  in each manifest instead. That would have given the volume's folder to
  About and Guide, which are confined from it, and could name one folder
  but not the package's, which changes with the theme.
- **Where they come from:** the package's `fonts/`, then those of the
  themes it inherits from, then the user's own in `/data/lib/fonts`. Only
  families the theme names are served. A family found there is the
  theme's, whatever the image has by that name, and one found nowhere is
  the base theme's.
- **They can't change under a reader.** Radharc copies a face into memory
  of its own, and every program maps that, so a face is in memory once.
  The image's faces are mapped too, no longer read whole by each program.
- **High contrast draws in the image's faces alone.** A face may have
  blank letters, and high contrast has to be the way back.
- **A face is hostile until read.** Limits: 16 MiB a face, 32 MiB together,
  128 files. The parser, shaper and glyph cache were gone over for it:
  numbers that no integer holds, glyph numbers that overflow, glyphs made
  of glyphs without end, lookups that run lookups, and glyphs of any size
  are refused or bounded. Crafted faces test each, and damaged ones the
  whole path.

## Next, in order

1. **Backdrop, icons and symbols.** The desk's picture needs an image
   reader within bounds.
2. **The one file:** open it to install it, and Save as theme to make one
   from what is on the screen (theming.md §13.4). A theme is tried with
   Use and kept with Save (`docs/design/hig.md`).
3. **Pointers and sounds.** The system has no sounds of its own yet.
4. **Palettes** from base16, Catppuccin and iTerm2, made into packages by
   a host tool.
5. **The boot picture.** The loader draws it, before there is a volume, so
   it has to be put where the loader reads.

## Costs

- A theme on the volume is read by Radharc, which is trusted with the
  whole screen. A theme file is at most 256 KiB, and its parser is the one
  that shipped themes already use. The theme file's parser has not been
  tested with damaged files as the faces' has, and should be before
  packages are passed around.
- An owner can make a screen they can't read. High contrast undoes it.
