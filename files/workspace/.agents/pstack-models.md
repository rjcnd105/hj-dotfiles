# pstack model configuration. One line per role. Delete a line to fall back to the skill default.
# `inherit-parent` or `auto` as a value: omit the subagent `model`. Claude Code then runs the subagent on `CLAUDE_CODE_SUBAGENT_MODEL` from settings.json, not on the parent chat model; Pi and Codex run it on the parent chat model (spawn a general-purpose subagent). Alias entries in a panel list still count toward its fan-out.
# `inherit-parent (<effort>)`: the level is the role's starting point, not a fixed value. Before each spawn, set the level from the job's difficulty and fit. Claude Code: set `effort` on `Agent`. Pi: pass the parent's `provider/id:<level>` as the subagent `model`. Codex: set `reasoning_effort` on `spawn_agent`. Use this ladder in place of the step adjustments in `poteto-mode`:
#   low: simple search and lookup.
#   medium: routine implementation, edits, and bounded checks.
#   high: implementation or debugging that crosses several files or has an unclear cause.
#   xhigh: judgment, synthesis, design, and adversarial review.
#   max: only the hardest or subtlest work.
# defaults: 3
# budget: large (xhigh)
feature, refactoring: inherit-parent (medium)
bug-fix: inherit-parent (high)
perf-issue: inherit-parent (medium)
hillclimb: inherit-parent (medium)
judgment and prose: inherit-parent (xhigh)
arena runners: inherit-parent (xhigh), inherit-parent (xhigh), inherit-parent (xhigh), inherit-parent (xhigh)
arena cross-judge pool: inherit-parent (xhigh), inherit-parent (xhigh), inherit-parent (xhigh), inherit-parent (xhigh)
swarm workers: inherit-parent (high)
interrogate reviewers: inherit-parent (xhigh), inherit-parent (xhigh), inherit-parent (xhigh), inherit-parent (xhigh)

# Claude Code only: the lines below replace the same roles above. Other harnesses ignore this block.
# Claude Code ladder: judgment, synthesis, design, and adversarial review start at `high`; `xhigh` only after `high` fell short; no `max`.
# budget (Claude Code): medium (high)
judgment and prose: inherit-parent (high)
arena runners: inherit-parent (high), inherit-parent (high)
arena cross-judge pool: inherit-parent (high)
interrogate reviewers: inherit-parent (high), inherit-parent (high)
