import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { modelInstructions } from "./load.mjs";

const digest = text => createHash("sha256").update(text).digest("hex");

// Codex retains hook output in the thread. Remember only a digest, never prompts.
function alreadySent({ session_id, agent_id, source }, text) {
  if (!session_id) return false;
  const cache = join(process.env.XDG_CACHE_HOME || join(homedir(), ".cache"), "model-instructions");
  const file = join(cache, digest(JSON.stringify([session_id, agent_id])));
  const previous = existsSync(file) ? readFileSync(file, "utf8") : "";
  const current = text && digest(text);
  if (previous === current) return source !== "compact" && source !== "clear";
  mkdirSync(cache, { recursive: true, mode: 0o700 });
  writeFileSync(file, current, { mode: 0o600 });
  return false;
}

const event = JSON.parse(readFileSync(0, "utf8"));
const hookEventName = event.hook_event_name;
const model = hookEventName === "PostModelSwitch" ? event.to_model : event.model;
const text = modelInstructions(model);
const additionalContext = text && `Model instructions for ${JSON.stringify(model)}:\n${text}`;
if (process.argv[2] === "codex" && alreadySent(event, additionalContext)) process.exit(0);
if (additionalContext) {
  console.log(JSON.stringify({ hookSpecificOutput: { hookEventName, additionalContext } }));
}
