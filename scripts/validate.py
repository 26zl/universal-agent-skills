#!/usr/bin/env python3
"""Validate repository structure without third-party dependencies."""

from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path

from sync_agent_stack import validate_profile


ROOT = Path(__file__).resolve().parents[1]
SKILLS = ROOT / "skills"
NAME_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
VERSION_RE = re.compile(r"^\d+\.\d+\.\d+$")
LINK_RE = re.compile(r"\[[^]]*]\(([^)]+)\)")
SKILL_REF_RE = re.compile(r"\$([a-z0-9]+(?:-[a-z0-9]+)*)")
ALLOWED_FIELDS = {
    "name",
    "description",
    "license",
    "compatibility",
    "metadata",
    "allowed-tools",
}


def referenced_skills(text: str) -> set[str]:
    return set(SKILL_REF_RE.findall(text))


def parse_frontmatter(text: str) -> tuple[dict[str, str], str]:
    lines = text.splitlines()
    if not lines or lines[0] != "---":
        raise ValueError("missing opening YAML delimiter")
    try:
        end = lines.index("---", 1)
    except ValueError as exc:
        raise ValueError("missing closing YAML delimiter") from exc

    metadata: dict[str, str] = {}
    for line in lines[1:end]:
        if not line.strip() or line.startswith((" ", "\t")):
            continue
        if ":" not in line:
            raise ValueError(f"invalid frontmatter line: {line!r}")
        key, value = line.split(":", 1)
        metadata[key.strip()] = value.strip().strip("\"'")
    return metadata, "\n".join(lines[end + 1 :]).strip()


def validate_skill(path: Path) -> list[str]:
    errors: list[str] = []
    skill_file = path / "SKILL.md"
    if not skill_file.is_file():
        return [f"{path}: missing SKILL.md"]

    text = skill_file.read_text(encoding="utf-8")
    try:
        metadata, body = parse_frontmatter(text)
    except ValueError as exc:
        return [f"{skill_file}: {exc}"]

    unknown = set(metadata) - ALLOWED_FIELDS
    if unknown:
        errors.append(f"{skill_file}: unsupported fields: {', '.join(sorted(unknown))}")

    name = metadata.get("name", "")
    description = metadata.get("description", "")
    if not NAME_RE.fullmatch(name):
        errors.append(f"{skill_file}: invalid name: {name!r}")
    if name != path.name:
        errors.append(f"{skill_file}: name must match directory {path.name!r}")
    if not description or len(description) > 1024:
        errors.append(f"{skill_file}: description must contain 1-1024 characters")
    if not body:
        errors.append(f"{skill_file}: instruction body is empty")
    if len(text.splitlines()) > 500:
        errors.append(f"{skill_file}: keep SKILL.md under 500 lines")
    if "TODO" in text:
        errors.append(f"{skill_file}: unresolved TODO marker")

    for raw_target in LINK_RE.findall(body):
        target = raw_target.split("#", 1)[0].strip()
        if not target or "://" in target or target.startswith(("#", "mailto:")):
            continue
        resolved = (path / target).resolve()
        try:
            resolved.relative_to(path.resolve())
        except ValueError:
            errors.append(f"{skill_file}: link escapes skill directory: {raw_target}")
            continue
        if not resolved.exists():
            errors.append(f"{skill_file}: broken relative link: {raw_target}")

    openai_yaml = path / "agents" / "openai.yaml"
    if openai_yaml.exists():
        yaml_text = openai_yaml.read_text(encoding="utf-8")
        if name not in referenced_skills(yaml_text):
            errors.append(f"{openai_yaml}: default_prompt must mention ${name}")
    return errors


def load_json(path: Path) -> dict:
    with path.open(encoding="utf-8") as handle:
        value = json.load(handle)
    if not isinstance(value, dict):
        raise ValueError("top-level JSON value must be an object")
    return value


def validate_plugin_versions(
    codex_version: object,
    claude_version: object,
    ref_type: str = "",
    ref_name: str = "",
) -> list[str]:
    errors: list[str] = []
    versions = {
        "Codex plugin": codex_version,
        "Claude plugin": claude_version,
    }
    for label, version in versions.items():
        if not isinstance(version, str) or not VERSION_RE.fullmatch(version):
            errors.append(f"{label} version must use MAJOR.MINOR.PATCH")
    if not errors and codex_version != claude_version:
        errors.append("Codex and Claude plugin versions must match")
    if ref_type == "tag":
        tag_match = re.fullmatch(r"v(\d+\.\d+\.\d+)", ref_name)
        if tag_match is None:
            errors.append(f"release tag {ref_name!r} must use vMAJOR.MINOR.PATCH")
        elif isinstance(codex_version, str) and tag_match.group(1) != codex_version:
            errors.append(
                f"release tag {ref_name} must match plugin version {codex_version}"
            )
    return errors


def validate_manifests(skill_names: list[str]) -> list[str]:
    errors: list[str] = []
    paths = [
        ROOT / ".codex-plugin" / "plugin.json",
        ROOT / ".claude-plugin" / "plugin.json",
        ROOT / ".claude-plugin" / "marketplace.json",
        ROOT / ".agents" / "plugins" / "marketplace.json",
    ]
    loaded: dict[Path, dict] = {}
    for path in paths:
        try:
            loaded[path] = load_json(path)
        except (OSError, ValueError, json.JSONDecodeError) as exc:
            errors.append(f"{path}: {exc}")

    for path in paths[:2]:
        manifest = loaded.get(path, {})
        if manifest.get("name") != "universal-agent-skills":
            errors.append(f"{path}: unexpected plugin name")
        if manifest.get("skills") != "./skills/":
            errors.append(f"{path}: skills must point to ./skills/")
    codex_version = loaded.get(paths[0], {}).get("version")
    claude_version = loaded.get(paths[1], {}).get("version")
    errors.extend(
        validate_plugin_versions(
            codex_version,
            claude_version,
            os.environ.get("GITHUB_REF_TYPE", ""),
            os.environ.get("GITHUB_REF_NAME", ""),
        )
    )

    prompt = loaded.get(paths[0], {}).get("interface", {}).get("defaultPrompt", [])
    if not isinstance(prompt, list) or not all(
        isinstance(line, str) for line in prompt
    ):
        errors.append(f"{paths[0]}: defaultPrompt must be a list of strings")
    else:
        missing = sorted(set(skill_names) - referenced_skills("\n".join(prompt)))
        if missing:
            errors.append(
                f"{paths[0]}: defaultPrompt must mention {', '.join(missing)}"
            )

    codex_market = loaded.get(paths[3], {})
    for plugin in codex_market.get("plugins", []):
        source = plugin.get("source", {})
        expected_ref = f"v{codex_version}"
        if source != {
            "source": "url",
            "url": "https://github.com/26zl/universal-agent-skills.git",
            "ref": expected_ref,
        }:
            errors.append(
                f"{paths[3]}: plugin source must use the versioned public repository URL"
            )
        policy = plugin.get("policy", {})
        if not {"installation", "authentication"} <= set(policy):
            errors.append(
                f"{paths[3]}: every plugin requires installation and authentication policy"
            )
        if not plugin.get("category"):
            errors.append(f"{paths[3]}: every plugin requires a category")
    return errors


def validate_adapters() -> list[str]:
    errors: list[str] = []
    path = ROOT / "adapters" / "agents.tsv"
    seen: set[str] = set()
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) != 3:
            errors.append(f"{path}:{number}: expected three tab-separated fields")
            continue
        agent, global_path, project_path = parts
        if not NAME_RE.fullmatch(agent):
            errors.append(f"{path}:{number}: invalid agent id")
        if agent in seen:
            errors.append(f"{path}:{number}: duplicate agent id")
        seen.add(agent)
        for value in (global_path, project_path):
            if Path(value).is_absolute() or ".." in Path(value).parts:
                errors.append(
                    f"{path}:{number}: adapter paths must be safe and relative"
                )
    required = {"codex", "claude", "opencode", "copilot", "universal"}
    if not required <= seen:
        errors.append(f"{path}: missing adapters: {', '.join(sorted(required - seen))}")
    return errors


def validate_ai_prompts_lock(path: Path, skills_dir: Path) -> list[str]:
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError as exc:
        return [f"{path}: {exc}"]
    errors: list[str] = []
    fields: dict[str, list[str]] = {}
    for number, line in enumerate(lines, 1):
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) != 2 or parts[0] not in {"source", "commit", "skill"}:
            errors.append(
                f"{path}:{number}: expected 'source', 'commit', or 'skill' and one value"
            )
            continue
        fields.setdefault(parts[0], []).append(parts[1])
    if len(fields.get("source", [])) != 1:
        errors.append(f"{path}: needs exactly one source line")
    commits = fields.get("commit", [])
    if len(commits) != 1 or not re.fullmatch(
        r"[0-9a-f]{40}(?:-dirty)?|unknown", commits[0]
    ):
        errors.append(f"{path}: needs one commit line with a full SHA")
    names = fields.get("skill", [])
    if not names:
        errors.append(f"{path}: lists no skills")
    if len(names) != len(set(names)):
        errors.append(f"{path}: lists a skill twice")
    for name in names:
        if (
            not NAME_RE.fullmatch(name)
            or not (skills_dir / name / "SKILL.md").is_file()
        ):
            errors.append(f"{path}: lists {name!r}, which is not a skill here")
    return errors


def validate_readme(path: Path, skill_names: list[str]) -> list[str]:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        return [f"{path}: {exc}"]
    missing = [name for name in skill_names if f"`{name}`" not in text]
    return [f"{path}: must mention {', '.join(missing)}"] if missing else []


def validate_profiles() -> list[str]:
    errors: list[str] = []
    profiles_dir = ROOT / "profiles"
    paths = sorted(profiles_dir.glob("*.json"))
    if not paths:
        return [f"{profiles_dir}: no agent stack profiles found"]
    for path in paths:
        try:
            profile = load_json(path)
        except (OSError, ValueError, json.JSONDecodeError) as exc:
            errors.append(f"{path}: {exc}")
            continue
        errors.extend(f"{path}: {error}" for error in validate_profile(profile))
    return errors


def main() -> int:
    errors: list[str] = []
    skill_dirs = sorted(path for path in SKILLS.iterdir() if path.is_dir())
    if not skill_dirs:
        errors.append(f"{SKILLS}: no skills found")
    for path in skill_dirs:
        errors.extend(validate_skill(path))
    skill_names = [path.name for path in skill_dirs]
    errors.extend(validate_manifests(skill_names))
    errors.extend(validate_readme(ROOT / "README.md", skill_names))
    errors.extend(validate_adapters())
    errors.extend(validate_profiles())
    errors.extend(validate_ai_prompts_lock(ROOT / "ai-prompts.lock", SKILLS))

    if os.name != "nt":
        for name in (
            "install.sh",
            "bootstrap.sh",
            "scripts/check_pin_freshness.py",
            "scripts/sync_agent_stack.py",
            "scripts/sync_hooks.py",
            "scripts/sync_instructions.py",
            "scripts/sync_opencode_config.py",
            "scripts/test-install.sh",
            "scripts/test_check_pin_freshness.py",
            "scripts/test_hooks.py",
            "scripts/test_sync_agent_stack.py",
            "scripts/test_sync_instructions.py",
            "scripts/test_sync_opencode_config.py",
        ):
            path = ROOT / name
            if path.exists() and not os.access(path, os.X_OK):
                errors.append(f"{path}: file is not executable")

    for name in ("hooks/guard.py", "hooks/opencode-guard.js"):
        if not (ROOT / name).is_file():
            errors.append(f"{ROOT / name}: required guard file is missing")

    if errors:
        for error in errors:
            print(f"ERROR: {error}", file=sys.stderr)
        return 1
    print(
        f"Validated {len(skill_dirs)} skills, plugin manifests, agent adapters, and stack profiles."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
