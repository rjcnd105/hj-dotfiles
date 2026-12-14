import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { modelInstructions } from "../files/workspace/.agents/model-instructions/load.mjs";
import minimalPrompt from "../files/workspace/.config/pi/extensions/minimal-prompt.js";

function temporaryDir(t) {
  const dir = mkdtempSync(join(tmpdir(), "model-instructions-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

test("literal model fragments select only matching directories and sorted Markdown", t => {
  const root = temporaryDir(t);
  for (const name of ["astra", "6.3-astra", "6x3-astra", ".hidden"]) mkdirSync(join(root, name));
  for (const [file, text] of Object.entries({
    "6.3-astra/20-b.md": "B", "6.3-astra/10-a.md": "A", "astra/general.md": "C",
    "6.3-astra/.draft.md": "hidden", "6.3-astra/notes.txt": "ignored", "6x3-astra/first.md": "wrong",
  })) writeFileSync(join(root, file), text);
  assert.equal(modelInstructions("openai/gpt-6.3-astra:batch", root), "A\n\nB\n\nC");
  assert.equal(modelInstructions("gpt-6.2-astra", root), "C");
  assert.equal(modelInstructions("gemini-4-neon", root), "");
  assert.equal(modelInstructions(undefined, root), "");
});

test("Pi adds guidance to the request without changing history or losing tools", () => {
  const hooks = {};
  minimalPrompt({ on: (event, cb) => { hooks[event] = cb; } });
  const messages = [{ role: "system", sections: { base: "keep" }, toolsAdded: [{ name: "read" }] }, { role: "user", content: "test" }];
  const before = structuredClone(messages);
  const request = id => hooks.context_with_system({ messages }, { model: { id } });
  const result = request("gpt-6.3-astra").messages;
  assert.match(result[0].sections.model_instructions, /Acceptance criteria/);
  assert.equal(result[0].sections.base, "keep");
  assert.deepEqual(result[0].toolsAdded, before[0].toolsAdded);
  assert.deepEqual(result[1], before[1]);
  assert.equal(request("unconfigured-test-model"), undefined);
  assert.deepEqual(messages, before);
});

test("only hook model metadata selects guidance; Codex avoids repeated context", t => {
  const cache = temporaryDir(t);
  const file = fileURLToPath(new URL("../files/workspace/.agents/model-instructions/hook.mjs", import.meta.url));
  function invoke(host, hook_event_name, fields) {
    const output = execFileSync(process.execPath, [file, host], {
      env: { XDG_CACHE_HOME: cache }, encoding: "utf8",
      input: JSON.stringify({ session_id: "test", hook_event_name, prompt: "6.3-astra", ...fields }),
    });
    if (!output) return "";
    const result = JSON.parse(output).hookSpecificOutput;
    assert.equal(result.hookEventName, hook_event_name);
    return result.additionalContext;
  }
  const model = "gpt-6.3-astra";
  const other = "unconfigured-test-model";
  assert.equal(invoke("claude", "SessionStart", {}), "");
  assert.match(invoke("claude", "PostModelSwitch", { from_model: other, to_model: model }), /Acceptance criteria/);
  assert.equal(invoke("claude", "PostModelSwitch", { from_model: model, to_model: other }), "");
  assert.match(invoke("codex", "SessionStart", { model }), /Acceptance criteria/);
  assert.equal(invoke("codex", "UserPromptSubmit", { model }), "");
  assert.match(invoke("codex", "SubagentStart", { model, agent_id: "child" }), /Acceptance criteria/);
  assert.match(invoke("codex", "SessionStart", { model, source: "compact" }), /Acceptance criteria/);
  assert.equal(invoke("codex", "UserPromptSubmit", { model: other }), "");
  assert.match(invoke("codex", "UserPromptSubmit", { model }), /Acceptance criteria/);
});
