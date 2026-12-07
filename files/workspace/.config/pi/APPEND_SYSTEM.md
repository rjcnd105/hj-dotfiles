# Pi notes

- For repositories with `.codegraph/`, use `codegraph context` or `codegraph explore` on demand. If the project has enabled the CodeGraph MCP, discover it with `describeNamespace("mcp__codegraph")` in `codemode`.
- In `codemode` scripts, always pass named keys inside tool argument objects (e.g. `tools.read({ path, offset, limit })`), never bare positional values inside `{}`.
- For web research or browser work, use the `ego-browser` skill's CLI through bash.
- Hindsight: start from injected `<hindsight_memory>`. Call `hindsight_reflect` (paid, ~40k input tokens) at most once per topic, only when a past decision, user correction, or recurring failure would change your answer and the brief, files, and docs do not settle it; skip it for narrow worker briefs and simple local edits.
