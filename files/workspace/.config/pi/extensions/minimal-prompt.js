// Filter Pi's model-facing loadout, not the shared skill files or command registry.
import { existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { modelInstructions } from "../../../.agents/model-instructions/load.mjs";
import { currentToolDeclarations } from "../tool-history.js";

const HIDDEN_TOOLS = new Set([
  "hindsight_search_pages",
  "hindsight_list_pages",
  "hindsight_read_page",
  "hindsight_capture_initiative",
  "hindsight_sync_status",
]);

const MANUAL_SKILLS = new Set([
  "ego-recorder",
  "game-po-async",
  "grilling",
  "hindsight-coding-agent",
  "input-replay",
  "pdf",
  "socratic-tutor",
]);
const MANUAL_TOOLS = new Set(["ask_gemini", "hindsight_diagnose"]);

const jjCache = new Map();

function inJjRepo(dir) {
  if (!jjCache.has(dir)) {
    let found = false;
    for (let d = dir; ; d = dirname(d)) {
      if (existsSync(join(d, ".jj"))) {
        found = true;
        break;
      }
      if (dirname(d) === d) break;
    }
    jjCache.set(dir, found);
  }
  return jjCache.get(dir);
}

function trimEmptyPages(message) {
  if (message.role !== "custom" || message.customType !== "hindsight" || typeof message.content !== "string") return message;
  // The configured "No pages in this bank" hint also appears when there ARE pages.
  const prefix = message.content.match(/^<hindsight_pages>[\s\S]*?<\/hindsight_pages>(?:\r?\n){0,2}/)?.[0];
  if (!prefix?.includes("\nNo pages yet —")) return message;
  const content = message.content.slice(prefix.length);
  return content ? { ...message, content } : null;
}

export default function (pi) {
  // Project onto each request: keep the session log intact across /model and compaction.
  const guidance = new Map();
  pi.on("context_with_system", ({ messages }, { model }) => {
    const current = currentToolDeclarations(messages, MANUAL_TOOLS);
    // On resume Pi can send yesterday's whole catalog followed by today's replacement.
    const catalog = current.findLast(m => m.role === "system" && m.sections?.skills !== undefined);
    const request = current.map(message => {
      if (message.role === "system" && message !== catalog && message.sections?.skills !== undefined) {
        const { skills, ...sections } = message.sections;
        return { ...message, sections };
      }
      return trimEmptyPages(message);
    });
    if (model && !guidance.has(model.id)) guidance.set(model.id, modelInstructions(model.id));
    const text = guidance.get(model?.id);
    if (text) {
      const head = request[0];
      const sections = { ...head.sections, model_instructions: `<model_instructions>\n${text}\n</model_instructions>` };
      request[0] = { ...head, sections };
    }
    if (request.some((m, i) => m !== messages[i])) return { messages: request.filter(Boolean) };
  });

  pi.on("before_agent_start", (event) => {
    const o = event.systemPromptOptions;
    if (Array.isArray(o.selectedTools)) {
      const requested = event.messageType === "user" ? event.prompt.trimStart().split(/\s+/, 1)[0] : undefined;
      o.selectedTools = o.selectedTools.filter(name => !HIDDEN_TOOLS.has(name) && !MANUAL_TOOLS.has(name));
      // The restored selection can omit a registered tool. Never override --exclude-tools.
      if (MANUAL_TOOLS.has(requested) && pi.getAllTools().some(t => t.name === requested)) {
        o.selectedTools.push(requested);
      }
      // Pi reuses the live loadout when selectedTools matches the base selection.
      if (pi.getActiveTools().some(name => MANUAL_TOOLS.has(name) && name !== requested)) {
        pi.setActiveTools(o.selectedTools);
      }
    }
    if (Array.isArray(o.skills)) {
      const jj = inJjRepo(o.cwd ?? process.cwd());
      o.skills = o.skills.filter(({ name }) => !MANUAL_SKILLS.has(name) && (name !== "jj" || jj));
    }
  });
}
