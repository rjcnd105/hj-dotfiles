# Pi notes

- The MCP server `codegraph` (repos with `.codegraph/`) is reached from `codemode` scripts as `mcp__codegraph`; read tool names once with `describeNamespace("mcp__codegraph")`.
- In `codemode` scripts, always pass named keys inside tool argument objects (e.g. `tools.read({ path, offset, limit })`), never bare positional values inside `{}`.
- For web research or browser interaction, read `~/.agents/skills/ego-browser/SKILL.md` and use its CLI through bash. Pass that skill path to research children.
