#!/usr/bin/env python3
"""Manage the guard hook registration for agents that can intercept tool calls.

Plugin installs load hooks/hooks.json automatically; a symlink install has no
plugin root, so the hook is registered in each client's own hook file instead.
OpenCode loads plugins from its own plugin directory, where a small shim
re-exports the real plugin from this checkout.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

from project_version import version_string
from sync_instructions import atomic_write
from sync_opencode_config import config_home

ROOT = Path(__file__).resolve().parent.parent
GUARD = ROOT / "hooks" / "guard.py"
PLUGIN = ROOT / "hooks" / "opencode-guard.js"
SHIM_MARKER = "// managed-by=universal-agent-skills; component=opencode-guard-shim"
HOOK_MARKER = "managed-by=universal-agent-skills guard-hook"
EVENT = "PreToolUse"
MATCHER = "Bash|Edit|Write|MultiEdit|NotebookEdit"
SUPPORTED_AGENTS = ("claude", "codex", "opencode", "copilot")


def claude_settings(home: Path) -> Path:
    return home / ".claude" / "settings.json"


def client_home(home: Path, variable: str, folder: str) -> Path:
    # The client's own override describes the real user's home; a redirected home
    # must stay contained, as for XDG_CONFIG_HOME.
    override = os.environ.get(variable)
    if override and home == Path.home():
        return Path(override).expanduser()
    return home / folder


def codex_hooks(home: Path) -> Path:
    return client_home(home, "CODEX_HOME", ".codex") / "hooks.json"


def copilot_hooks(home: Path) -> Path:
    folder = client_home(home, "COPILOT_HOME", ".copilot")
    return folder / "hooks" / "universal-agent-skills.json"


def opencode_plugin(home: Path) -> Path:
    return config_home(home) / "opencode" / "plugins" / "universal-agent-skills.js"


def shim() -> str:
    return (
        f"{SHIM_MARKER}\n"
        f'export {{ UniversalAgentSkillsGuard }} from "{PLUGIN.as_uri()}";\n'
    )


def entry() -> dict:
    # Mirrors hooks/hooks.json so the entry survives whichever platform reads it; a
    # missing interpreter exits 0 rather than blocking every call. The path is left
    # as this machine renders it, since a checkout path does not port anyway.
    windows = (
        "if (-not (Get-Command python -ErrorAction SilentlyContinue)) { exit 0 }; "
        f'python "{GUARD}"; exit $LASTEXITCODE  # {HOOK_MARKER}'
    )
    return {
        "matcher": MATCHER,
        "hooks": [
            {
                "type": "command",
                "command": (
                    f'command -v python3 >/dev/null 2>&1 || exit 0; python3 "{GUARD}"'
                    f"  # {HOOK_MARKER}"
                ),
                # Codex reads commandWindows and Copilot CLI reads windows.
                "commandWindows": windows,
                "windows": windows,
                "timeout": 10,
                "statusMessage": "Checking always-on rules...",
            }
        ],
    }


def owns_hook(hook: object) -> bool:
    # Key ownership on a unique marker baked into the command rather than on the
    # guard path: the marker survives a checkout move yet, unlike the bare
    # "/hooks/guard.py" path, never claims a user's own unrelated guard hook.
    if not isinstance(hook, dict):
        return False
    return HOOK_MARKER in str(hook.get("command", ""))


def owned(group: object) -> bool:
    if not isinstance(group, dict):
        return False
    hooks = group.get("hooks")
    return isinstance(hooks, list) and any(owns_hook(hook) for hook in hooks)


def without_guard(group: object) -> object | None:
    # A group may hold foreign hooks beside ours, so prune per hook and drop the
    # group only once nothing of the user's is left in it.
    if not owned(group):
        return group
    kept = [hook for hook in group["hooks"] if not owns_hook(hook)]
    return {**group, "hooks": kept} if kept else None


def replace_entry(settings: dict, *, uninstall: bool) -> tuple[dict, bool]:
    hooks = settings.get("hooks")
    if hooks is not None and not isinstance(hooks, dict):
        raise ValueError("the file has a non-object 'hooks' value")

    groups = (hooks or {}).get(EVENT, [])
    if not isinstance(groups, list):
        raise ValueError(f"the file has a non-array '{EVENT}' value")

    kept = [pruned for pruned in map(without_guard, groups) if pruned is not None]
    if uninstall and kept == groups:
        return settings, False
    if not uninstall:
        kept.append(entry())

    remaining = {**(hooks or {}), EVENT: kept}
    if not kept:
        del remaining[EVENT]
    updated = {**settings, "hooks": remaining}
    if not remaining:
        del updated["hooks"]
    return updated, updated != settings


def plan_json(
    path: Path, *, uninstall: bool, empty: dict | None = None
) -> tuple[Path, str | None, bool]:
    # A file that exists only for hooks is given its empty form, so that uninstall
    # removes it once no hook is left. A symlink stays, because its target is the
    # user's own file.
    raw = path.read_text(encoding="utf-8") if path.exists() else ""
    settings = json.loads(raw) if raw.strip() else dict(empty or {})
    if not isinstance(settings, dict):
        raise ValueError(f"{path.name} must contain a JSON object")
    updated, changed = replace_entry(settings, uninstall=uninstall)
    if not changed:
        return path, None, False
    if uninstall and updated == empty and not path.is_symlink():
        return path, None, True
    return path, json.dumps(updated, indent=2, ensure_ascii=False) + "\n", True


def plan_claude(home: Path, *, uninstall: bool) -> tuple[Path, str | None, bool]:
    return plan_json(claude_settings(home), uninstall=uninstall)


def plan_codex(home: Path, *, uninstall: bool) -> tuple[Path, str | None, bool]:
    return plan_json(codex_hooks(home), uninstall=uninstall, empty={})


def plan_copilot(home: Path, *, uninstall: bool) -> tuple[Path, str | None, bool]:
    return plan_json(copilot_hooks(home), uninstall=uninstall, empty={"version": 1})


def plan_opencode(home: Path, *, uninstall: bool) -> tuple[Path, str | None, bool]:
    path = opencode_plugin(home)
    current = path.read_text(encoding="utf-8") if path.exists() else ""
    # Ownership keys on the marker alone, so a shim written by an earlier checkout
    # path stays updatable and removable instead of becoming unmanaged.
    if current and not current.startswith(SHIM_MARKER):
        raise ValueError(f"refusing to replace an unmanaged plugin: {path}")
    if uninstall:
        return path, None, bool(current)
    desired = shim()
    return path, desired, current != desired


PLANNERS = {
    "claude": plan_claude,
    "codex": plan_codex,
    "opencode": plan_opencode,
    "copilot": plan_copilot,
}


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Audit, install, or remove the tool-call guard."
    )
    parser.add_argument("--version", action="version", version=version_string())
    parser.add_argument("--apply", action="store_true", help="Write planned changes")
    parser.add_argument(
        "--uninstall", action="store_true", help="Remove only the managed guard"
    )
    parser.add_argument(
        "--check", action="store_true", help="Exit non-zero when state differs"
    )
    parser.add_argument(
        "--agent",
        action="append",
        choices=SUPPORTED_AGENTS,
        help="Limit to an agent; repeat for more than one",
    )
    args = parser.parse_args(argv)
    if args.apply and args.check:
        parser.error("--apply and --check cannot be combined")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv or sys.argv[1:])
    home = Path(os.environ.get("UAS_HOME") or Path.home()).expanduser()
    selected = tuple(dict.fromkeys(args.agent or SUPPORTED_AGENTS))
    drift = failed = False

    required_sources = [(GUARD, "guard hook")]
    if "opencode" in selected:
        required_sources.append((PLUGIN, "OpenCode plugin"))
    for source, label in required_sources:
        if not args.uninstall and not source.is_file():
            print(f"error: {label} is missing: {source}", file=sys.stderr)
            return 1

    for agent in selected:
        try:
            path, content, changed = PLANNERS[agent](home, uninstall=args.uninstall)
        except (OSError, UnicodeError, ValueError) as exc:
            # The files are independent, so one that cannot be read leaves no other
            # client without its guard.
            print(f"error: {agent}: {exc}", file=sys.stderr)
            failed = True
            continue

        if not changed:
            print(f"unchanged [{agent}]: {path}")
            continue
        drift = True
        operation = "remove guard from" if args.uninstall else "install guard in"
        if not args.apply:
            print(f"would {operation} [{agent}]: {path}")
            continue
        try:
            if content is None:
                if path.exists():
                    path.unlink()
                print(f"removed [{agent}]: {path}")
            else:
                atomic_write(path, content)
                print(f"updated [{agent}]: {path}")
                if agent == "codex" and not args.uninstall:
                    print(
                        "next [codex]: trust the guard with /hooks; until then Codex skips it"
                    )
        except OSError as exc:
            print(f"error: {agent}: {exc}", file=sys.stderr)
            failed = True

    if failed or (args.check and drift):
        return 1
    if not args.apply:
        print("guard audit complete; no changes were made")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
