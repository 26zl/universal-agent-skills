# Agent compatibility

Verified against public documentation on 2026-07-22, and the guard on 2026-12-29 as described under [Guard hook](#guard-hook).

## Open Agent Skills format

The [Agent Skills specification](https://agentskills.io/specification) defines a skill as a directory with `SKILL.md`. Required frontmatter is `name` and `description`; optional resources commonly live in `scripts/`, `references/`, and `assets/`.

This repository uses only portable frontmatter in canonical skills. Codex-specific UI metadata is isolated under each skill's `agents/openai.yaml`.

## Codex

Codex reads repository skills from `.agents/skills` and user skills from `~/.agents/skills`. It follows symbolic links. Native plugins use `.codex-plugin/plugin.json`, can bundle a root `skills/` directory, and can be listed through `.agents/plugins/marketplace.json`.

Sources: [OpenAI build skills](https://learn.chatgpt.com/docs/build-skills), [OpenAI build plugins](https://learn.chatgpt.com/docs/build-plugins).

## Claude Code

Claude Code reads project skills from `.claude/skills` and personal skills from `~/.claude/skills`. Current versions follow skill-directory symbolic links. Native plugins use `.claude-plugin/plugin.json`; marketplace metadata can point to the repository root with `"source": "./"`.

Sources: [Claude Code skills](https://code.claude.com/docs/en/slash-commands), [Claude Code plugins](https://code.claude.com/docs/en/plugins), [Claude plugin marketplaces](https://code.claude.com/docs/en/plugin-marketplaces).

## OpenCode

OpenCode reads project skills from `.opencode/skills`, `.claude/skills`, and `.agents/skills`. It reads corresponding global locations under `~/.config/opencode/skills`, `~/.claude/skills`, and `~/.agents/skills`.

Global rules live in `~/.config/opencode/AGENTS.md`. OpenCode resolves its configuration directory as `OPENCODE_CONFIG_DIR`, else `$XDG_CONFIG_HOME/opencode`, else `~/.config/opencode`; the stack reconciler merges its MCP entries into `opencode.jsonc` there, or into `opencode.json` when only that file exists.

Plugins load from `~/.config/opencode/plugins` and `.opencode/plugins`. A plugin's `tool.execute.before` handler runs before each tool call and aborts it by throwing, which is the OpenCode equivalent of a Claude Code `PreToolUse` hook and the second place `hooks/guard.py` is enforced.

The plugin documentation does not enumerate tool names or their argument keys; only `bash` and `read` appear in examples. The guard therefore covers `bash`, `edit`, and `write`, whose argument shapes are observable, and deliberately maps no others. Add a name here only after confirming it against a running OpenCode.

Sources: [OpenCode Agent Skills](https://opencode.ai/docs/skills), [OpenCode rules](https://opencode.ai/docs/rules), [OpenCode plugins](https://opencode.ai/docs/plugins).

## GitHub Copilot

GitHub Copilot discovers project skills from `.github/skills`, `.agents/skills`, and `.claude/skills`; Copilot CLI also discovers personal skills from `~/.copilot/skills` and `~/.agents/skills`. This repository deliberately shares the Codex `~/.agents/skills` installation instead of writing duplicate Copilot copies.

Repository-wide editor instructions live in `.github/copilot-instructions.md`. Copilot CLI additionally reads personal instructions from `~/.copilot/copilot-instructions.md` and supports plugins and MCP servers. VS Code Agent Mode consumes skills and repository instructions, but it does not provide byte-for-byte compatibility with every Claude Code hook or command.

Sources: [GitHub Copilot Agent Skills](https://docs.github.com/en/copilot/concepts/agents/about-agent-skills), [custom-instruction support](https://docs.github.com/en/copilot/reference/custom-instructions-support), [Copilot plugins](https://docs.github.com/en/copilot/concepts/agents/about-plugins).

## Guard hook

Claude Code, Codex, and Copilot CLI load the plugin's `hooks/hooks.json` and set `CLAUDE_PLUGIN_ROOT`. They call the same `PreToolUse` event, but the tool input differs, and `hooks/guard.py` reads each form:

| Client | Shell command | File change | Reason for a block |
| --- | --- | --- | --- |
| Claude Code | `Bash` with `command` | `Write` with `content`, `Edit` with `new_string` | stderr |
| Codex | `Bash` with `command` | `apply_patch` with the whole patch in `command` | stderr |
| Copilot CLI | `Bash` with `command` | `Write` with `file_text`, `Edit` with `new_str`, or `Edit` with the patch itself as input | A JSON decision on stdout; without it the agent sees only the exit code |

Tried on 2026-12-29 on macOS with Claude Code 2.1.358, Codex CLI 0.180.0, and Copilot CLI 1.0.129, as a plugin and through `scripts/sync_hooks.py`. A local stand-in for the model asked for an ordinary command, a force-push, an edit that adds a token, and one that removes it; the second and third were blocked and the others ran. Not tried: Windows, Copilot in an editor or as a cloud agent, and the trust dialog in Codex, which the test bypassed.

Limits to know about:

- Codex skips a hook until it is trusted in `/hooks`, and `codex exec` does not report that it was skipped.
- Copilot CLI denies the call when a hook fails, where the others let it through. On Windows it reads `windows`, not `commandWindows`, so the hook file has both.
- The hook does not see tools that the provider runs itself, such as hosted web search.

Sources: [Claude Code hooks](https://code.claude.com/docs/en/hooks), [Codex hooks](https://learn.chatgpt.com/docs/hooks), [Copilot hooks](https://docs.github.com/en/copilot/reference/hooks-reference).

## Other agents

The `universal` adapter installs to `.agents/skills`, a common Agent Skills target. Support and precedence vary by client. Add a row to `adapters/agents.tsv` only after verifying both its global and project discovery paths from current primary documentation.
