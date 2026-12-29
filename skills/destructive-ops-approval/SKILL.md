---
name: destructive-ops-approval
description: Obtain explicit confirmation before irreversible or outward-facing operations such as force-pushes, history rewrites, mass deletion, data migrations, or production changes, and prefer the reversible alternative when one exists. Use when an action could destroy data, rewrite shared history, or change systems other people depend on; do not use to stall routine, easily reversible work.
license: MIT
---

# Destructive Ops Approval

Irreversible actions get a human decision first, every time. Routine work gets done without one.

## Which actions need approval

- **Approval first:** force-pushing, rewriting shared history, deleting branches or tags others may use, mass-deleting files or records, dropping schemas, changing production configuration, and anything else that destroys what cannot be rebuilt.
- **No ceremony:** local work that can be rebuilt or restored, such as deleting a merged local branch or clearing the folder the build writes to. Do it and say what you did, without a request for approval, a backup, or a note on blast radius and rollback.

The target decides, not the wording of the request: a local branch with commits that exist nowhere else, or an ignored folder with files that no build creates, needs approval first.

## Rules for actions that need approval

- State the action, the blast radius, and the rollback plan, then wait for explicit approval.
- Approval covers one action in one context; it does not carry over to the next occasion or a wider scope.
- Prefer the reversible form when one exists: soft deletes, archives, expiring backups, feature flags, force-with-lease over force, dry run before apply.
- Take a verified backup or snapshot before an approved destructive step, and confirm the restore path works.
- Scope credentials and commands to the narrowest target that completes the task; never widen a destructive command to save a step.
- If the target's state does not match what the approval assumed, stop and re-confirm instead of proceeding.

## Boundaries

- Organizational emergency procedures override this skill's pacing; follow them exactly.
