# themeux

A lightweight bash theme switcher for Linux dotfiles. Define color palettes once in a TOML theme file, and themeux substitutes them into your config templates, symlinks everything into place, and reloads the programs that changed. Requires bash 4+, GNU coreutils and Python 3.11+ (for the built-in `tomllib`). `generate-from` additionally needs [matugen](https://github.com/InioX/matugen).

WARNING: Made in large part by Claude Code, be careful when handling sensitive files.

## How it works

```
userHome/              # mirror of $HOME; files use {{table.key}} placeholders
themes/                # one <name>.toml file per theme
themes/template.theme  # template used by `generate-from`
hooks.toml             # commands that reload programs after an apply
active/                # auto-generated processed configs (git-ignored)
```

When you run `themeux apply <theme>`:

1. Each `{{table.key}}` in `userHome/` templates is replaced with the matching value from `themes/<theme>.toml`.
2. Files are rendered into a staging directory, and only the ones that changed are moved into `active/` with atomic renames, so apps watching a config never see it missing.
3. Symlinks are created from `$HOME` (or `STOW_TARGET`) pointing into `active/`. Files whose template was deleted or ignored are removed along with their symlinks.
4. Hooks from `hooks.toml` run for programs whose files changed.

## Use cases

- Swap between color schemes (Nord, Tokyo Night, …) across every app at once.
- Keep a single source of truth for colors. Change one value in a `.theme` file and it propagates everywhere.
- Works with any text-based config: Alacritty, Polybar, i3, tmux, zsh, Firefox userChrome, nvim, ...

## Installation

```sh
git clone <repo-url>
cd themeux 
make install        # installs to ~/.local/bin/themeux
```

Requires `~/.local/bin` to be on your `PATH`. To uninstall:

```sh
make uninstall
```

## Usage

```
themeux apply <theme>     # apply a theme (--no-hooks to skip reload hooks)
themeux reload [hook...]  # run hooks from hooks.toml now (all, or the named ones)
themeux list              # list available themes
themeux status            # show the currently active theme
themeux scan              # list all {{placeholders}} used in userHome templates
themeux new-theme <name>  # scaffold a new .toml theme from your templates
themeux generate-from <wallpaper> [--name N] [--mode dark|light] [--force] [--print]
                          # build a theme from a wallpaper with matugen
themeux rm <theme>...     # delete theme files (-y skips the prompt)
themeux unstow            # remove symlinks placed by the last apply
```

## Adding your own config files

Mirror the file's path under `userHome/` and replace any color or style values with `{{table.key}}` placeholders, where the path is the key's dotted path in the theme's TOML:

```toml
# userHome/.config/alacritty/alacritty.toml
[colors.primary]
background = '{{alacritty.bg}}'
foreground = '{{alacritty.fg}}'
```

Run `themeux scan` to see every placeholder your templates reference, then make sure each theme defines them all.

## Creating a theme

Scaffold a new theme pre-populated with every variable your templates use:

```sh
themeux new-theme mytheme
```

Fill in the values in `themes/mytheme.toml`:

```toml
name = "mytheme"            # -> {{name}}

[alacritty]
bg = "#1e1e2e"              # -> {{alacritty.bg}}
fg = "#cdd6f4"
opacity = 0.90

[alacritty.normal]
red = "#f38ba8"             # -> {{alacritty.normal.red}}
# ...
```

Then apply it:

```sh
themeux apply mytheme
```

### Generating a theme from a wallpaper

```sh
themeux generate-from ~/Pictures/forest.jpg --name forest
```

matugen extracts a palette from the image (`background`, `foreground`, `accent`, `red`, `green`, ...), which fills in the `{{ expressions }}` in `themes/template.theme`. Expressions can pass values through filters, e.g. `{{ red | lighten 0.08 }}` or `{{ green | mix background 0.8 }}`. Run `themeux generate-from --help` for the full list of palette names and filters.

## Hooks

`hooks.toml` lists commands that reload programs after an apply. A hook runs only when one of its `files` changed:

```toml
[hooks.polybar]
files = [".config/polybar/*"]          # relative to userHome/, same rules as themeux.ignore
when = "pgrep -x polybar >/dev/null"   # optional: skip unless this succeeds
detach = true                          # optional: don't wait for it to finish
run = "~/.config/polybar/launch.sh"
```

Hooks get `$THEMEUX_THEME`, `$THEMEUX_DIR` and `$THEMEUX_CHANGED` in their environment. A failing hook is reported but does not fail the apply.

## Configuration

The optional `config` file in the repo root lets you override the symlink target:

```sh
# config
STOW_TARGET=/home/yourname   # defaults to $HOME
```

Environment variables set before invoking `themeux` take precedence over `config`.
