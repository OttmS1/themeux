#!/usr/bin/env python3
"""Run themeux hooks from hooks.toml.

Each hook is a table under [hooks]:

    [hooks.tmux]
    files   = [".config/tmux/*"]        # optional; patterns relative to userHome/
    when    = "tmux has-session"        # optional; shell test, hook skipped if it fails
    run     = "tmux source-file ~/.config/tmux/tmux.conf"   # required; run with bash
    detach  = false                     # optional; true = start in background and don't wait
    timeout = 10                        # optional; seconds before a non-detached hook is killed

Patterns follow themeux.ignore: without a slash they match the file name at any
depth, with a slash they match the whole path. A hook without `files` runs on
every apply. After `apply`, a hook runs only if one of its files changed;
`themeux reload` runs every hook regardless.

Hooks get these environment variables:
    THEMEUX_THEME    name of the applied theme
    THEMEUX_DIR      the themeux config dir (userHome/, themes/, ...)
    THEMEUX_CHANGED  matching changed files, one per line (relative to userHome/)
"""
import argparse
import fnmatch
import os
import subprocess
import sys
import tomllib

KEYS = {"files", "when", "run", "detach", "timeout"}


def die(msg):
    sys.exit(f"Error: {msg}")


def load_hooks(path):
    try:
        with open(path, "rb") as f:
            data = tomllib.load(f)
    except FileNotFoundError:
        return {}
    except tomllib.TOMLDecodeError as e:
        die(f"{path}: {e}")

    unknown_top = set(data) - {"hooks"}
    if unknown_top:
        die(f"{path}: unknown top-level key(s): {', '.join(sorted(unknown_top))} (hooks go under [hooks.<name>])")
    hooks = data.get("hooks", {})
    for name, h in hooks.items():
        where = f"{path}: [hooks.{name}]"
        if not isinstance(h, dict):
            die(f"{where} must be a table")
        if set(h) - KEYS:
            die(f"{where}: unknown key(s): {', '.join(sorted(set(h) - KEYS))}")
        if not isinstance(h.get("run"), str) or not h["run"].strip():
            die(f"{where}: 'run' is required")
        files = h.get("files")
        if files is not None and not (isinstance(files, list) and all(isinstance(p, str) for p in files)):
            die(f"{where}: 'files' must be a list of strings")
        if "when" in h and not isinstance(h["when"], str):
            die(f"{where}: 'when' must be a string")
        if not isinstance(h.get("detach", False), bool):
            die(f"{where}: 'detach' must be true or false")
        if not isinstance(h.get("timeout", 10), (int, float)) or h.get("timeout", 10) <= 0:
            die(f"{where}: 'timeout' must be a positive number")
    return hooks


def matches(pattern, rel_path):
    target = rel_path if "/" in pattern else os.path.basename(rel_path)
    return fnmatch.fnmatchcase(target, pattern)


def log_path():
    base = os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache")
    os.makedirs(os.path.join(base, "themeux"), exist_ok=True)
    return os.path.join(base, "themeux", "hooks.log")


def run_hook(name, hook, env):
    if "when" in hook:
        cond = subprocess.run(["bash", "-c", hook["when"]], env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if cond.returncode != 0:
            return "skipped", None

    if hook.get("detach", False):
        log = open(log_path(), "a")
        log.write(f"--- {name}\n")
        log.flush()
        subprocess.Popen(["bash", "-c", hook["run"]], env=env, stdin=subprocess.DEVNULL,
                         stdout=log, stderr=log, start_new_session=True)
        return "started", None

    try:
        res = subprocess.run(["bash", "-c", hook["run"]], env=env, stdin=subprocess.DEVNULL,
                             capture_output=True, text=True, timeout=hook.get("timeout", 10))
    except subprocess.TimeoutExpired:
        return "failed", f"timed out after {hook.get('timeout', 10)}s"
    if res.returncode != 0:
        detail = (res.stderr or res.stdout).strip().splitlines()[-3:]
        return "failed", f"exit {res.returncode}" + ("".join(f"\n      {l}" for l in detail))
    return "ok", None


def main():
    ap = argparse.ArgumentParser(prog="themeux hooks", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--hooks-file", required=True)
    ap.add_argument("--theme", default="")
    ap.add_argument("--dir", default="")
    ap.add_argument("--changed-stdin", action="store_true",
                    help="read NUL-separated changed paths from stdin; run only matching hooks")
    ap.add_argument("names", nargs="*", help="only run these hooks")
    a = ap.parse_args()

    hooks = load_hooks(a.hooks_file)
    unknown = set(a.names) - set(hooks)
    if unknown:
        die(f"no such hook(s): {', '.join(sorted(unknown))}. Defined: {', '.join(hooks) or '(none)'}")

    changed = None
    if a.changed_stdin:
        changed = [p for p in sys.stdin.buffer.read().decode().split("\0") if p]

    failures = 0
    for name, hook in hooks.items():
        if a.names and name not in a.names:
            continue
        patterns = hook.get("files")
        if patterns is None:
            hits = changed or []
        else:
            pool = changed if changed is not None else []
            hits = [p for p in pool if any(matches(pat, p) for pat in patterns)]
            # after apply: nothing this hook watches changed
            if changed is not None and not hits:
                continue

        env = dict(os.environ, THEMEUX_THEME=a.theme, THEMEUX_DIR=a.dir,
                   THEMEUX_CHANGED="\n".join(hits))
        status, detail = run_hook(name, hook, env)
        if status == "skipped":
            # only worth mentioning when the user asked for this hook explicitly
            if changed is None:
                print(f"  {name}: skipped ('when' check failed)")
            continue
        print(f"  {name}: {status}" + (f" ({detail})" if detail else ""))
        failures += status == "failed"

    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
