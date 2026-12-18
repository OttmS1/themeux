#!/bin/bash
# Theme Switcher — apply color/style themes to config files via symlinks
#
# Usage:  themeux <command> [args]
#
# Directory layout:
#   userHome/   — mirror of $HOME; files use {{table.key}} placeholder syntax
#   themes/     — one <name>.toml file per theme
#   active/     — auto-generated; do not edit by hand
#   .stow_target — symlink target set by `themeux stow-target` (default: $HOME)

set -euo pipefail

SCRIPT_DIR="__THEMEUX_DIR__"
THEMES_DIR="$SCRIPT_DIR/themes"
USER_HOME_DIR="$SCRIPT_DIR/userHome"
ACTIVE_DIR="$SCRIPT_DIR/active"
STOW_TARGET_FILE="$SCRIPT_DIR/.stow_target"
ACTIVE_THEME_FILE="$SCRIPT_DIR/.active_theme"
IGNORE_FILE="$SCRIPT_DIR/themeux.ignore"
TEMPLATE_FILE="$THEMES_DIR/template.theme"
GENERATOR="$SCRIPT_DIR/generate.py"
HOOKS_FILE="$SCRIPT_DIR/hooks.toml"
HOOK_RUNNER="$SCRIPT_DIR/hooks.py"

# Template placeholders: {{name}}, {{alacritty.bg}}, {{nvim.status.normal.fg}}
PLACEHOLDER_RE='\{\{[a-z0-9_]+(\.[a-z0-9_]+)*\}\}'

# Symlink target: $STOW_TARGET from the environment, else the saved one, else $HOME
if [[ -z "${STOW_TARGET:-}" && -s "$STOW_TARGET_FILE" ]]; then
    STOW_TARGET="$(<"$STOW_TARGET_FILE")"
fi
STOW_TARGET="${STOW_TARGET:-$HOME}"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

die() { echo "Error: $*" >&2; exit 1; }

# Return 0 if the relative path should be excluded per themeux.ignore.
# Patterns without a slash are matched against the basename only.
# Patterns with a slash are matched against the full relative path.
is_ignored() {
    local rel_path="$1"
    [[ -f "$IGNORE_FILE" ]] || return 1

    local filename
    filename="$(basename "$rel_path")"

    while IFS= read -r pattern; do
        [[ -z "$pattern" || "$pattern" == \#* ]] && continue
        if [[ "$pattern" == */* ]]; then
            [[ "$rel_path" == $pattern ]] && return 0
        else
            [[ "$filename" == $pattern ]] && return 0
        fi
    done < "$IGNORE_FILE"
    return 1
}

# For each file in active/, create a symlink at the corresponding path under
# $STOW_TARGET. mkdir -p follows existing directory symlinks (e.g. ~/.config ->
# dotfiles/.config), so intermediate paths are handled correctly.
link_active() {
    while IFS= read -r -d '' src_file; do
        local relative="${src_file#"$ACTIVE_DIR"/}"
        local dest="$STOW_TARGET/$relative"
        # Already correct: leave it alone (no inotify event for watching apps)
        [[ -L "$dest" && "$(readlink "$dest")" == "$src_file" ]] && continue
        mkdir -p "$(dirname "$dest")"
        # Create the link beside dest, then rename it over dest in one atomic step.
        # (ln -sf unlinks first, leaving a moment where dest does not exist.)
        local tmp_link
        tmp_link="$(dirname "$dest")/.themeux-link.$$"
        ln -sfn "$src_file" "$tmp_link"
        mv -Tf "$tmp_link" "$dest"
    done < <(find "$ACTIVE_DIR" -type f -print0)
}

# Remove the symlink at $STOW_TARGET/<relative> if it points into $ACTIVE_DIR.
unlink_one() {
    local dest="$STOW_TARGET/$1"
    [[ -L "$dest" ]] || return 0
    local target
    target="$(readlink "$dest")"
    # Resolve relative symlinks so we can compare against $ACTIVE_DIR
    [[ "$target" != /* ]] && target="$(dirname "$dest")/$target"
    target="$(realpath -m "$target")"
    [[ "$target" == "$ACTIVE_DIR"/* ]] && rm "$dest"
    return 0
}

# Remove every symlink under $STOW_TARGET that points into $ACTIVE_DIR.
unlink_active() {
    while IFS= read -r -d '' src_file; do
        unlink_one "${src_file#"$ACTIVE_DIR"/}"
    done < <(find "$ACTIVE_DIR" -type f -print0)
}

# Load a TOML theme file into a named associative array, flattening nested
# tables into dotted keys:  [alacritty.normal] red = "#f00"  ->  alacritty.normal.red
# Parsing is done by python3's built-in tomllib (Python 3.11+).
read -r -d '' TOML_FLATTEN <<'PY' || true
import sys, tomllib

def fmt(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    return str(v)

def walk(table, prefix=""):
    for key, value in table.items():
        if isinstance(value, dict):
            walk(value, f"{prefix}{key}.")
        else:
            sys.stdout.write(f"{prefix}{key}\0{fmt(value)}\0")

try:
    with open(sys.argv[1], "rb") as f:
        walk(tomllib.load(f))
except tomllib.TOMLDecodeError as e:
    sys.exit(f"{sys.argv[1]}: {e}")
PY

load_theme() {
    local theme_file="$1"
    local -n _vars="$2"

    # Output is NUL-separated key/value pairs; read it straight from the pipe,
    # since command substitution would drop the NULs.
    local key value
    while IFS= read -r -d '' key && IFS= read -r -d '' value; do
        _vars["$key"]="$value"
    done < <(python3 -c "$TOML_FLATTEN" "$theme_file")
    wait $! || die "Failed to parse theme file $theme_file"
}

# Substitute every {{table.key}} in src with the matching theme value, write to dest.
# Uses bash parameter expansion so special characters in values are treated literally.
process_file() {
    local src="$1"
    local dest="$2"
    local -n _theme="$3"

    # Append a sentinel so command substitution does not strip trailing newlines
    local content
    content=$(cat "$src"; printf x)
    content="${content%x}"

    for key in "${!_theme[@]}"; do
        # Quoted replacement so a literal & in a value is not expanded (bash 5.2 patsub_replacement)
        content="${content//"{{$key}}"/"${_theme[$key]}"}"
    done

    printf '%s' "$content" > "$dest"
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------

cmd_apply() {
    local theme_name="" run_hooks=1
    for arg in "$@"; do
        case "$arg" in
            --no-hooks) run_hooks=0 ;;
            -*)         die "Unknown option for apply: $arg" ;;
            *)          [[ -z "$theme_name" ]] || die "apply takes one theme name"; theme_name="$arg" ;;
        esac
    done
    [[ -n "$theme_name" ]] || die "No theme specified. Run '$(basename "$0") list' to see options."

    local theme_file="$THEMES_DIR/$theme_name.toml"
    [[ -f "$theme_file" ]] || die "Theme '$theme_name' not found (expected $theme_file)."

    declare -A theme_vars
    load_theme "$theme_file" theme_vars

    # Render everything into a staging dir first, then move changed files into
    # active/ with atomic renames. Files that apps watch (e.g. hyprland.lua) are
    # never missing, even briefly, and unchanged files are not touched at all.
    local staging="$ACTIVE_DIR.new"
    rm -rf "$staging"
    mkdir -p "$staging" "$ACTIVE_DIR"
    trap 'rm -rf "$staging"' EXIT

    local file_count=0 ignored_count=0 changed_count=0 removed_count=0
    local -a changed_files=()   # relative paths that were updated or removed, for hooks
    while IFS= read -r -d '' src_file; do
        local relative_path="${src_file#"$USER_HOME_DIR"/}"

        if is_ignored "$relative_path"; then
            ignored_count=$(( ignored_count + 1 ))
            continue
        fi

        local staged="$staging/$relative_path"
        mkdir -p "$(dirname "$staged")"
        if grep -qI '' "$src_file" 2>/dev/null; then
            process_file "$src_file" "$staged" theme_vars
        else
            cp "$src_file" "$staged"
        fi
        file_count=$(( file_count + 1 ))
    done < <(find "$USER_HOME_DIR" -type f -print0)

    # Drop files no longer produced (template deleted or newly ignored), with their symlinks
    while IFS= read -r -d '' old; do
        local relative="${old#"$ACTIVE_DIR"/}"
        [[ -e "$staging/$relative" ]] && continue
        unlink_one "$relative"
        rm -f "$old"
        echo "Removed $relative"
        changed_files+=("$relative")
        removed_count=$(( removed_count + 1 ))
    done < <(find "$ACTIVE_DIR" -type f -print0)
    find "$ACTIVE_DIR" -mindepth 1 -type d -empty -delete

    # Install changed files (rename within the same filesystem is atomic)
    while IFS= read -r -d '' staged; do
        local relative="${staged#"$staging"/}"
        local dest="$ACTIVE_DIR/$relative"
        if [[ -f "$dest" ]] && cmp -s "$staged" "$dest"; then
            continue
        fi
        mkdir -p "$(dirname "$dest")"
        mv -f "$staged" "$dest"
        echo "Updated $relative"
        changed_files+=("$relative")
        changed_count=$(( changed_count + 1 ))
    done < <(find "$staging" -type f -print0)

    rm -rf "$staging"
    trap - EXIT

    echo "Processed $file_count file(s): $changed_count updated, $removed_count removed (ignored: $ignored_count)"

    # Create symlinks from STOW_TARGET pointing into active/
    link_active

    printf '%s\n' "$theme_name" > "$ACTIVE_THEME_FILE"
    echo "Applied theme: $theme_name  (symlinks placed in $STOW_TARGET)"

    # Reload programs whose files changed. A failing hook is reported but does not
    # fail the apply: the theme is already in place.
    if (( run_hooks )) && [[ -f "$HOOKS_FILE" ]]; then
        local hook_output
        hook_output=$(printf '%s\0' "${changed_files[@]}" \
            | python3 "$HOOK_RUNNER" --hooks-file "$HOOKS_FILE" --theme "$theme_name" \
                --dir "$SCRIPT_DIR" --changed-stdin 2>&1) \
            || echo "Warning: some hooks failed" >&2
        [[ -n "$hook_output" ]] && printf 'Hooks:\n%s\n' "$hook_output"
    fi
    return 0
}

# Run hooks by hand, whether or not their files changed (still honouring 'when').
cmd_reload() {
    [[ -f "$HOOKS_FILE" ]] || die "No hooks file at $HOOKS_FILE"
    local theme=""
    [[ -s "$ACTIVE_THEME_FILE" ]] && theme="$(cat "$ACTIVE_THEME_FILE")"
    echo "Running hooks:"
    python3 "$HOOK_RUNNER" --hooks-file "$HOOKS_FILE" --theme "$theme" --dir "$SCRIPT_DIR" "$@"
}

cmd_list() {
    echo "Available themes:"
    local found=0
    for theme_file in "$THEMES_DIR"/*.toml; do
        [[ -f "$theme_file" ]] || continue
        echo "  $(basename "$theme_file" .toml)"
        found=1
    done
    [[ $found -eq 1 ]] || echo "  (none — add .toml files to $THEMES_DIR)"
}

cmd_status() {
    if [[ -f "$ACTIVE_THEME_FILE" ]] && [[ -s "$ACTIVE_THEME_FILE" ]]; then
        echo "Active theme: $(cat "$ACTIVE_THEME_FILE")"
    else
        echo "No theme currently applied."
    fi
}

# Print every {{placeholder}} found across all userHome templates
cmd_scan() {
    echo "Variables referenced in userHome templates:"
    local vars
    vars=$(grep -rhoE "$PLACEHOLDER_RE" "$USER_HOME_DIR" 2>/dev/null | sort -u)
    if [[ -n "$vars" ]]; then
        echo "$vars" | sed 's/^/  /'
    else
        echo "  (none found — userHome may be empty)"
    fi
}

# Scaffold a new .toml theme file pre-populated with every variable found in userHome
cmd_new_theme() {
    local theme_name="${1:-}"
    [[ -n "$theme_name" ]] || die "No theme name specified."

    local theme_file="$THEMES_DIR/$theme_name.toml"
    [[ ! -f "$theme_file" ]] || die "Theme '$theme_name' already exists at $theme_file."

    # Group dotted placeholders into TOML tables: top-level keys first, then [table] sections
    grep -rhoE "$PLACEHOLDER_RE" "$USER_HOME_DIR" 2>/dev/null \
        | sed 's/{{//; s/}}//' \
        | sort -u \
        | python3 -c '
import sys
name = sys.argv[1]
tables = {}
for path in sys.stdin.read().split():
    table, _, key = path.rpartition(".")
    tables.setdefault(table, []).append(key)
print(f"# Theme: {name}\n")
for table in sorted(tables):
    if table:
        print(f"\n[{table}]")
    for key in tables[table]:
        print(f"{key} = \"{name}\"" if (table, key) == ("", "name") else f"{key} = \"\"")
' "$theme_name" > "$theme_file"

    echo "Created $theme_file"
    echo "Fill in the values, then run: $(basename "$0") apply $theme_name"
}

# Build themes/<name>.toml from a wallpaper: matugen extracts a palette, which
# fills in the {{ expressions }} in themes/template.theme (see generate.py).
cmd_generate_from() {
    [[ $# -ge 1 ]] || die "No wallpaper specified. Usage: $(basename "$0") generate-from <wallpaper> [options]"
    [[ -f "$TEMPLATE_FILE" ]] || die "Template not found at $TEMPLATE_FILE"
    command -v matugen >/dev/null || die "matugen is required (pacman -S matugen)"

    python3 "$GENERATOR" --template "$TEMPLATE_FILE" --themes-dir "$THEMES_DIR" "$@"
}

# Delete one or more themes/<name>.toml files.
cmd_rm() {
    local yes=0 force=0
    local -a names=()
    for arg in "$@"; do
        case "$arg" in
            -y|--yes)   yes=1 ;;
            -f|--force) force=1 ;;
            -*)         die "Unknown option for rm: $arg" ;;
            *)          names+=("$arg") ;;
        esac
    done
    (( ${#names[@]} )) || die "No theme specified. Usage: $(basename "$0") rm <theme>... [-y] [--force]"

    local active=""
    [[ -s "$ACTIVE_THEME_FILE" ]] && active="$(cat "$ACTIVE_THEME_FILE")"

    # Validate everything before deleting anything
    local -a files=()
    local name
    for name in "${names[@]}"; do
        name="${name%.toml}"
        [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] || die "Invalid theme name '$name'."
        [[ "$name" != "template" ]] || die "'template' is the generate-from template, not a theme."
        [[ -f "$THEMES_DIR/$name.toml" ]] || die "Theme '$name' not found (expected $THEMES_DIR/$name.toml)."
        if [[ "$name" == "$active" ]] && (( ! force )); then
            die "'$name' is the active theme. Apply another theme first, or pass --force."
        fi
        files+=("$THEMES_DIR/$name.toml")
    done

    if (( ! yes )); then
        [[ -t 0 ]] || die "Not a terminal; pass --yes to confirm deletion."
        printf 'Delete %s? [y/N] ' "$(printf '%s ' "${files[@]##*/}" | sed 's/ $//')"
        local reply
        read -r reply
        [[ "$reply" == [yY] || "$reply" == [yY][eE][sS] ]] || { echo "Aborted."; return 1; }
    fi

    local f
    for f in "${files[@]}"; do
        rm -- "$f"
        echo "Deleted $f"
    done
    if [[ " ${names[*]%.toml} " == *" $active "* ]] && [[ -n "$active" ]]; then
        echo "Note: '$active' was the active theme; its files stay applied until you apply another theme."
    fi
}

cmd_unstow() {
    if [[ ! -d "$ACTIVE_DIR" ]]; then
        echo "No active/ directory found; nothing to remove."
        return
    fi
    unlink_active
    printf '' > "$ACTIVE_THEME_FILE"
    echo "Removed symlinks from $STOW_TARGET."
}

# Show or change where symlinks are placed. If a theme is applied, its links
# move from the old target to the new one.
cmd_stow_target() {
    local dir="${1:-}"
    if [[ -z "$dir" ]]; then
        echo "$STOW_TARGET"
        return
    fi
    [[ -d "$dir" ]] || die "Not a directory: $dir"
    dir="$(realpath "$dir")"

    local applied=0
    [[ -s "$ACTIVE_THEME_FILE" && -d "$ACTIVE_DIR" ]] && applied=1
    (( applied )) && unlink_active

    printf '%s\n' "$dir" > "$STOW_TARGET_FILE"
    STOW_TARGET="$dir"

    if (( applied )); then
        link_active
        echo "Moved symlinks to $dir."
    fi
    echo "Stow target: $dir"
}

cmd_help() {
    cat <<EOF
Usage: $(basename "$0") <command> [args]

Commands:
  apply <theme> [--no-hooks]
                    Substitute theme values into userHome templates, symlink them,
                    then run hooks for programs whose files changed
  reload [hook...]  Run hooks from hooks.toml now (all, or the named ones)
  list              List available themes
  status            Show the currently active theme
  scan              List all {{placeholders}} used across userHome templates
  new-theme <name>  Create a scaffolded .toml theme from userHome variables
  generate-from <wallpaper> [options]
                    Generate themes/<name>.toml from a wallpaper using matugen
                    and themes/template.theme. Options:
                      --name NAME      theme name (default: wallpaper filename)
                      --mode MODE      dark (default) or light
                      --scheme TYPE    matugen scheme, e.g. scheme-vibrant,
                                       scheme-content (default: scheme-tonal-spot)
                      --prefer P       saturation (default), darkness, lightness, ...
                      --contrast N     -1 to 1
                      --force          overwrite an existing theme
                      --print          print palette + theme, write nothing
  rm <theme>... [-y] [--force]
                    Delete theme files (asks first; -y skips the prompt,
                    --force allows deleting the active theme)
  unstow            Remove symlinks placed by the last apply
  stow-target [dir] Show or set where symlinks are placed (default: \$HOME).
                    Moves existing links. \$STOW_TARGET in the environment
                    overrides the saved value.

Template syntax (in userHome files):
  Use {{table.key}} where a theme value should be inserted, using the
  dotted path of the key in the theme's TOML file. Names must match
  [a-z0-9_.]+ (e.g. {{alacritty.bg}}, {{nvim.status.normal.fg}}).

Theme file format (themes/<name>.toml), standard TOML:
  name = "nord"            # -> {{name}}

  [alacritty]
  bg = "#2E3440"           # -> {{alacritty.bg}}
  opacity = 0.90           # -> {{alacritty.opacity}}

  [nvim.status]
  normal = { fg = "#2E3440", bg = "#81A1C1" }   # -> {{nvim.status.normal.fg}}

Theme template (themes/template.theme):
  A theme file whose values use {{ palette_name | filter args }}, e.g.
    bg = "{{background}}"
    accent_shimmer = "{{accent | lighten 0.12}}"
    user = {{foreground | ansi256}}
  Run '$(basename "$0") generate-from --help' for the full palette and filters.

Hooks (./hooks.toml):
  Commands that reload programs after apply, e.g.
    [hooks.tmux]
    files = [".config/tmux/*"]           # run when these generated files change
    when  = "tmux has-session"           # optional; skip unless this succeeds
    run   = "tmux source-file ~/.config/tmux/tmux.conf"
  Optional: detach = true (don't wait), timeout = 10 (seconds). See hooks.toml.

Ignore file (./themeux.ignore):
  List patterns (one per line) for files in userHome/ to skip.
  Patterns without a slash match the filename at any depth.
  Patterns with a slash match the full path relative to userHome/.
  Lines starting with # are comments.
EOF
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

case "${1:-}" in
    apply)          shift; cmd_apply "$@" ;;
    reload)         shift; cmd_reload "$@" ;;
    list)           cmd_list               ;;
    status)         cmd_status             ;;
    scan)           cmd_scan               ;;
    new-theme)      cmd_new_theme "${2:-}" ;;
    generate-from)  shift; cmd_generate_from "$@" ;;
    rm)             shift; cmd_rm "$@" ;;
    unstow)         cmd_unstow             ;;
    stow-target)    cmd_stow_target "${2:-}" ;;
    help|--help|-h) cmd_help               ;;
    *)              cmd_help; exit 1       ;;
esac
