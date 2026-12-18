# themeux

Bash theme switcher for Linux dotfiles. You write color values once in a TOML theme, and themeux fills them into your config templates, symlinks the results into `$HOME`, and reloads the programs whose configs changed.


## Dependencies

- bash 4+ and GNU coreutils
- Python 3.11+ (uses `tomllib`)
- [matugen](https://github.com/InioX/matugen), only for `generate-from`

## Install

```sh
git clone <repo-url> && cd themeux
make install      # installs to ~/.local/bin/themeux (must be on PATH)
make uninstall
```

## How it works

```
userHome/              mirror of $HOME; templates use {{table.key}} placeholders
themes/<name>.toml     one file per theme
themes/template.theme  template for generate-from
hooks.toml             reload commands
themeux.ignore         globs (relative to userHome/) to skip
active/                rendered configs (git-ignored)
```

`themeux apply <theme>` replaces each `{{table.key}}` with the value at that dotted path in the theme file. It renders into a staging directory and moves only changed files into `active/` with atomic renames, so apps watching a config never see it missing. Then it symlinks `$HOME` (or `STOW_TARGET`) into `active/`, removes files whose templates are gone or ignored, and runs hooks for the files that changed.

Template and theme:

```toml
# userHome/.config/alacritty/alacritty.toml
[colors.primary]
background = '{{alacritty.bg}}'

# themes/mytheme.toml
[alacritty]
bg = "#1e1e2e"
```

## Usage

```
themeux apply <theme> [--no-hooks]   apply a theme
themeux reload [hook...]             run all hooks, or the named ones
themeux list                         list themes
themeux status                       show the active theme
themeux scan                         list every placeholder in userHome/
themeux new-theme <name>             create a theme stub with every placeholder
themeux generate-from <image> [--name N] [--mode dark|light] [--force] [--print]
themeux rm <theme>... [-y]           delete themes
themeux unstow                       remove symlinks from the last apply
```

`generate-from` has matugen pull a palette from the image and fills the expressions in `themes/template.theme`, which can use filters like `{{ red | lighten 0.08 }}` or `{{ green | mix background 0.8 }}`. See `themeux generate-from --help` for palette names and filters.

## Hooks

A hook runs only when one of its `files` changed:

```toml
[hooks.polybar]
files = [".config/polybar/*"]          # same glob rules as themeux.ignore
when = "pgrep -x polybar >/dev/null"   # optional guard
detach = true                          # optional: don't wait
run = "~/.config/polybar/launch.sh"
```

Hooks receive `$THEMEUX_THEME`, `$THEMEUX_DIR` and `$THEMEUX_CHANGED`. A failing hook gets reported but doesn't fail the apply.

## Config

Set `STOW_TARGET=/some/path` in `config` to symlink somewhere other than `$HOME`. Environment variables override `config`.
