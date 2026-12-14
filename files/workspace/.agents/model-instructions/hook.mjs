import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { modelInstructions } from "./load.mjs";

const digest = text => createHash("sha256").update(text).digest("hex");

// Codex and agy retain injected text in the conversation. Cache only digests.
function alreadySent(sessionId, scope, text, source) {
  if (!sessionId) return false;
  const cache = join(process.env.XDG_CACHE_HOME || join(homedir(), ".cache"), "model-instructions");
  const file = join(cache, digest(JSON.stringify([sessionId, scope])));
  const previous = existsSync(file) ? readFileSync(file, "utf8") : "";
  const current = text && digest(text);
  if (previous === current) return source !== "compact" && source !== "clear";
  mkdirSync(cache, { recursive: true, mode: 0o700 });
  writeFileSync(file, current, { mode: 0o600 });
  return false;
}

const event = JSON.parse(readFileSync(0, "utf8"));
const host = process.argv[2];
const hookEventName = event.hook_event_name;
const model = host === "agy" ? event.modelName
  : hookEventName === "PostModelSwitch" ? event.to_model : event.model;
const text = modelInstructions(model);
const additionalContext = text && `Model instructions for ${JSON.stringify(model)}:\n${text}`;
if (host === "agy") {
  // Switching back replays the original system step, even after --continue.
  const injectSteps = additionalContext && !alreadySent(event.conversationId, ["agy", model], additionalContext)
    ? [{ systemMessage: { systemMessage: additionalContext } }]
    : [];
  console.log(JSON.stringify({ injectSteps }));
} else {
  if (host === "codex" && alreadySent(event.session_id, event.agent_id, additionalContext, event.source)) process.exit(0);
  if (additionalContext) console.log(JSON.stringify({ hookSpecificOutput: { hookEventName, additionalContext } }));
}
