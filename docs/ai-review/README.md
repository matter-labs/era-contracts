# AI review

- `docs/`: review guides the team shares and reviews like any other doc. Each starts with `# <title>` and
  `## Relevant files`, so an agent reads a guide only when the change touches those files.
- `commands/<member>/`: review prompts team members experiment with, run by `scripts/agent-review.sh` from the
  prompt's folder. They are reviewed for clear security issues only.

The `/ai-review` skill is [`.claude/skills/ai-review/SKILL.md`](../../.claude/skills/ai-review/SKILL.md);
`.agents/skills/ai-review` links to it for Codex.
