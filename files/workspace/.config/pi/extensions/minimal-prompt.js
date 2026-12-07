// Trims Pi's prompt: unused Hindsight page/sync tools (this bank keeps no pages)
// and the `jj` skill outside jj repositories.
import { existsSync } from "node:fs";
import { dirname, join } from "node:path";

const HIDDEN_TOOLS = new Set([
  "hindsight_search_pages",
  "hindsight_list_pages",
  "hindsight_read_page",
  "hindsight_capture_initiative",
  "hindsight_sync_status",
]);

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

export default function (pi) {
  pi.on("before_agent_start", (event) => {
    const o = event.systemPromptOptions;
    if (Array.isArray(o.selectedTools)) {
      o.selectedTools = o.selectedTools.filter((name) => !HIDDEN_TOOLS.has(name));
    }
    if (Array.isArray(o.skills) && !inJjRepo(o.cwd ?? process.cwd())) {
      o.skills = o.skills.filter((skill) => skill.name !== "jj");
    }
  });
}
