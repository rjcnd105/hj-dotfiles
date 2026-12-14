import { readdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(fileURLToPath(import.meta.url));

export function modelInstructions(model, base = root) {
  if (typeof model !== "string" || !model) return "";

  // Match trusted directory names, never treat a provider's model ID as a path.
  const matches = readdirSync(base, { withFileTypes: true })
    .filter(d => d.isDirectory() && !d.name.startsWith(".") && model.includes(d.name))
    .map(d => d.name).sort();

  const blocks = [];
  for (const match of matches) {
    const dir = join(base, match);
    const files = readdirSync(dir, { withFileTypes: true })
      .filter(f => f.isFile() && !f.name.startsWith(".") && f.name.endsWith(".md"))
      .map(f => f.name).sort();
    for (const file of files) {
      const text = readFileSync(join(dir, file), "utf8").trim();
      if (text) blocks.push(text);
    }
  }
  return blocks.join("\n\n");
}
