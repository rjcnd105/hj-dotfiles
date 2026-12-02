---
trigger: model_decision
description: "Apply before spawning subagents from any pstack skill (architect, arena, swarm, tdd, sharpen, etc.) to use the user's configured model routing and reasoning budget."
---

# pstack Model Routing

Before a pstack skill spawns a subagent, read `~/.agents/pstack-models.md` and
apply its per-role model and reasoning settings. It is intentionally kept out of
always-on rules.
