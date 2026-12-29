#!/usr/bin/env python3
"""Block tool calls that break the rules a model-invoked skill cannot enforce.

Reads a PreToolUse payload from Claude Code, Codex, or Copilot CLI on stdin.
Exit 2 blocks the call and returns the reason to the agent; any other failure
exits 0 so a broken guard never stops legitimate work.
"""

from __future__ import annotations

import json
import re
import sys

BLOCK = 2

# Approved destructive commands re-run with this prefix; the marker keeps the
# approval visible in the transcript instead of silently relaxing the guard.
ALLOW = re.compile(r"\bUAS_ALLOW=1\b")

# Documentation and tests must be able to quote a violation. A marker on the same
# line exempts that one match and stays greppable, unlike splitting the literal.
ALLOW_INLINE = "uas-allow"

# Values shaped so they cannot validate against a real service are the documented
# way to write examples, so they must not trip the secret rules.
PLACEHOLDER = re.compile(
    r"x{4,}|\.{3}|example|placeholder|redacted|changeme|dummy|fake|sample|"
    r"your[-_]|my[-_]|<[^>]{1,40}>|\{\{|\$\{|test[-_]?key",
    re.IGNORECASE,
)

SECRETS = (
    (re.compile(r"sk-ant-[A-Za-z0-9_-]{16,}"), "Anthropic API key"),
    (re.compile(r"\bsk-[A-Za-z0-9]{32,}"), "OpenAI-style API key"),
    (re.compile(r"\bgh[pousr]_[A-Za-z0-9]{20,}"), "GitHub token"),
    (re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}"), "GitHub fine-grained token"),
    (re.compile(r"\bAKIA[0-9A-Z]{16}\b"), "AWS access key id"),
    (re.compile(r"\bxox[abprs]-[A-Za-z0-9-]{10,}"), "Slack token"),
    (re.compile(r"\bAIza[A-Za-z0-9_-]{35}\b"), "Google API key"),
    (re.compile(r"-----BEGIN (?:[A-Z ]+ )?PRIVATE KEY-----"), "private key"),
)

AI_VENDOR_NAMES = (
    "claude",
    "anthropic",
    "chatgpt",
    "gpt-[0-9]",
    "openai",
    "copilot",
    "codex",
    "cursor",
    "gemini",
    "devin",
)
# The footer rule drops names that read as ordinary prose; an attribution trailer
# keeps them because its own prefix already makes the match unambiguous.
AMBIGUOUS_IN_PROSE = ("cursor",)
AI_VENDORS = "|".join(AI_VENDOR_NAMES)
AI_FOOTER_VENDORS = "|".join(
    name for name in AI_VENDOR_NAMES if name not in AMBIGUOUS_IN_PROSE
)
AI_TRACES = (
    (
        re.compile(rf"(?mi)^[ \t]*(?:Co-Authored-By|Signed-off-by):.*(?:{AI_VENDORS})"),
        "AI attribution trailer",
    ),
    (
        re.compile(rf"(?i)generated (?:with|by) \[?(?:{AI_FOOTER_VENDORS})"),
        "generated-with footer",
    ),
    (re.compile(r"\N{ROBOT FACE}"), "robot signature"),
)

# Rules match within one shell segment; a separator ends the command that a flag
# could otherwise be borrowed from.
SEGMENT = r"[^|;&\n]*"
# The pipe rule keeps "&" because query strings use it, and a fetch joined by "&&"
# to an interpreter is still fetch-then-execute.
PIPED_SEGMENT = r"[^|;\n]*"

REMOTE_EXEC = re.compile(
    rf"\b(?:curl|wget)\b{PIPED_SEGMENT}\|\s*(?:sudo\s+)?(?:[a-z]*sh|python[0-9.]*|perl|ruby|node)\b"
)

GIT_PUSH_FORCE = re.compile(
    rf"\bgit\b{SEGMENT}\bpush\b{SEGMENT}(?<![\w-])(?:-f|--force)(?![\w-])"
)
# Double quotes keep $HOME expanding but turn "~" into a literal file name, so only
# the variable forms are accepted inside them.
HOME_VARIABLE = r"(?:\$HOME|\$\{HOME\})"
ROOT_OR_HOME = (
    rf"(?:/{{1,2}}\*?|(?:~|{HOME_VARIABLE})(?:/\*?)?"
    rf"""|"(?:/|{HOME_VARIABLE}/?)"/?\*?|'/'/?\*?)"""
)
RM_TARGET = re.compile(rf"\brm\b(?:\s+-[\w-]*)*\s+{ROOT_OR_HOME}(?=[\s;&|)]|$)")
RECURSIVE_FLAG = r"(?:-[A-Za-z]*[rR][A-Za-z]*|--recursive)"
FORCE_FLAG = r"(?:-[A-Za-z]*f[A-Za-z]*|--force)"
RM_RECURSIVE_FORCE = re.compile(
    rf"\brm\b(?=.*\s{RECURSIVE_FLAG}(?!\S))(?=.*\s{FORCE_FLAG}(?!\S))"
)

DESTRUCTIVE = (
    (
        lambda c: bool(GIT_PUSH_FORCE.search(c)),
        "force-push (use --force-with-lease)",
    ),
    (
        lambda c: bool(re.search(rf"\bgit\b{SEGMENT}\breset\b{SEGMENT}--hard", c)),
        "git reset --hard",
    ),
    (
        lambda c: bool(re.search(r"\bgit\s+filter-(?:branch|repo)\b", c)),
        "history rewrite",
    ),
    (
        lambda c: bool(re.search(rf"\bgit\b{SEGMENT}\bpush\b{SEGMENT}--delete\b", c)),
        "remote branch or tag deletion",
    ),
    (
        lambda c: bool(RM_TARGET.search(c) and RM_RECURSIVE_FORCE.search(c)),
        "recursive delete of a root or home path",
    ),
    (
        lambda c: bool(
            re.search(
                r"(?i)\b(?:drop\s+(?:table|database|schema)|truncate\s+table)\b", c
            )
        ),
        "destructive SQL",
    ),
)


def allows_inline(text: str, index: int) -> bool:
    # The preceding line counts because code formatters relocate a trailing comment
    # when they reflow arguments, which would silently void a same-line marker.
    end = text.find("\n", index)
    head = text if end < 0 else text[:end]
    return any(ALLOW_INLINE in line.lower() for line in head.rsplit("\n", 2)[-2:])


def scan_text(text: str, rules: tuple) -> list[str]:
    findings = []
    for pattern, label in rules:
        for match in pattern.finditer(text):
            if PLACEHOLDER.search(match.group(0)):
                continue
            if allows_inline(text, match.start()):
                continue
            findings.append(label)
            break
    return findings


def patched_text(patch: str) -> str:
    """Keep only what a patch adds, so removing a secret is not mistaken for writing it."""
    lines = []
    for line in patch.split("\n"):
        if line.startswith("+"):
            lines.append(line[1:])
        elif not line.startswith("-"):
            # A context line keeps its place, so a marker still reaches one line only.
            lines.append(line if ALLOW_INLINE in line.lower() else "")
    return "\n".join(lines)


def edited_text(tool_name: str, tool_input: dict | str) -> str:
    # Codex sends a patch as the command of apply_patch, Copilot CLI as the whole input.
    if isinstance(tool_input, str):
        return patched_text(tool_input)
    if tool_name == "apply_patch":
        return patched_text(str(tool_input.get("command", "")))
    # Copilot CLI names the written text file_text and new_str.
    keys = ("content", "file_text", "new_string", "new_str", "new_source", "command")
    parts = [str(tool_input.get(key, "")) for key in keys]
    edits = tool_input.get("edits")
    if isinstance(edits, list):
        parts += [
            str(edit.get("new_string", "")) for edit in edits if isinstance(edit, dict)
        ]
    return "\n".join(part for part in parts if part)


def review(tool_name: str, tool_input: dict | str) -> list[str]:
    text = edited_text(tool_name, tool_input)
    if not text:
        return []

    findings = scan_text(text, SECRETS + AI_TRACES)
    if tool_name != "Bash":
        return findings

    # Matching is on raw command text, so a destructive command quoted inside a
    # string is blocked too; UAS_ALLOW=1 covers that case rather than a shell parser.
    command = str(tool_input.get("command", ""))
    if REMOTE_EXEC.search(command):
        findings.append("remote script piped into an interpreter")
    if not ALLOW.search(command):
        findings += [label for predicate, label in DESTRUCTIVE if predicate(command)]
    return findings


def main() -> int:
    try:
        payload = json.load(sys.stdin)
        tool_name = str(payload.get("tool_name", ""))
        tool_input = payload.get("tool_input") or {}
        if not isinstance(tool_input, (dict, str)):
            return 0
        findings = review(tool_name, tool_input)
    except (OSError, ValueError, TypeError, AttributeError, re.error):
        return 0

    if not findings:
        return 0

    reason = (
        "universal-agent-skills guard blocked this call: "
        + "; ".join(dict.fromkeys(findings))
        + ".\nRemove the violation. To quote it on purpose, put a uas-allow comment on "
        "its own line directly above it; for an approved destructive command ask the "
        "user first and re-run it prefixed with UAS_ALLOW=1."
    )
    # Claude Code and Codex return stderr to the agent; Copilot CLI returns only a
    # reason that comes as a JSON decision.
    print(
        json.dumps({"permissionDecision": "deny", "permissionDecisionReason": reason})
    )
    print(reason, file=sys.stderr)
    return BLOCK


if __name__ == "__main__":
    raise SystemExit(main())
