import assert from "node:assert/strict";
import test from "node:test";
import { mkdtempSync, mkdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import minimalPrompt from "../files/workspace/.config/pi/extensions/minimal-prompt.js";

function loadHooks(registered = manualTools) {
  const hooks = {};
  let active = [...normalTools];
  minimalPrompt({
    on(event, handler) { hooks[event] = handler; },
    getAllTools: () => registered.map(name => ({ name })),
    getActiveTools: () => active,
    setActiveTools: names => { active = names; },
  });
  // Pi 1.10 uses the live loadout if handlers didn't change the base selection.
  hooks.run = (prompt, base = normalTools) => {
    const options = { selectedTools: [...base] };
    hooks.before_agent_start({ messageType: "user", prompt, systemPromptOptions: options });
    if (JSON.stringify(options.selectedTools) !== JSON.stringify(base)) active = options.selectedTools;
    return active;
  };
  return hooks;
}

const manualSkills = [
  "game-po-async", "grilling", "pdf", "input-replay", "socratic-tutor", "hindsight-coding-agent", "ego-recorder",
];
const manualTools = ["ask_gemini", "hindsight_diagnose"];
const normalTools = ["read", "codemode", "hindsight_reflect", "hindsight_ingest_document", "vcc_recall"];

test("manual skills stay registered but aren't advertised; jj remains project-specific", t => {
  const cwd = mkdtempSync(join(tmpdir(), "pi-skills-"));
  t.after(() => rmSync(cwd, { recursive: true, force: true }));
  const repo = join(cwd, "repo");
  mkdirSync(join(repo, ".jj"), { recursive: true });
  const skills = [...manualSkills, "jj", "hc-team"].map(name => ({ name }));
  const copy = structuredClone(skills);
  const { before_agent_start } = loadHooks();
  for (const dir of [cwd, repo, join(repo, "sub")]) {
    const options = { cwd: dir, skills };
    before_agent_start({ messageType: "user", prompt: "hello", systemPromptOptions: options });
    assert.deepEqual(options.skills.map(s => s.name), dir === cwd ? ["hc-team"] : ["jj", "hc-team"]);
    assert.deepEqual(skills, copy);
  }
});

test("only a leading, explicit tool name opts the user into that tool for this run", () => {
  const { before_agent_start } = loadHooks();
  const selectedTools = [...normalTools, "hindsight_search_pages", ...manualTools];
  function tools(prompt, messageType = "user") {
    const options = { selectedTools };
    before_agent_start({ messageType, prompt, systemPromptOptions: options });
    return options.selectedTools;
  }
  for (const name of manualTools) {
    assert.deepEqual(tools("mention " + name), normalTools);
    assert.deepEqual(tools(name + "_test"), normalTools);
    assert.deepEqual(tools(name, "custom"), normalTools);
    assert.deepEqual(tools(name), [...normalTools, name]);
    assert.deepEqual(tools("  " + name + " 확인"), [...normalTools, name]);
    assert.deepEqual(tools("next"), normalTools);
  }
  assert.deepEqual(tools(undefined, "custom"), normalTools);
});

test("resuming after explicit use can enable a registered tool again without defeating exclusions", () => {
  const { run } = loadHooks(["hindsight_diagnose"]);
  assert.deepEqual(run("ask_gemini"), normalTools);
  for (let i = 0; i < 2; i++) {
    assert.deepEqual(run("hindsight_diagnose"), [...normalTools, "hindsight_diagnose"]);
    assert.deepEqual(run("next"), normalTools);
  }
});

test("replaying a session uses just the current skill catalog without rewriting the log", () => {
  const { context_with_system } = loadHooks();
  const messages = [
    { role: "system", sections: { base: "keep", skills: "legacy" } },
    { role: "user", content: "/skill:pdf" },
    { role: "system", sections: { tools: "keep", skills: "manual" } },
    { role: "system", sections: { skills: "current" } },
  ];
  const copy = structuredClone(messages);
  const request = context_with_system({ messages }, {}).messages;
  assert.deepEqual(request.map(m => m.sections), [{ base: "keep" }, undefined, { tools: "keep" }, { skills: "current" }]);
  assert.deepEqual(request[1], messages[1]);
  assert.deepEqual(messages, copy);
});

test("stale schemas don't replay; calls, results and unrelated updates survive", () => {
  const { context_with_system } = loadHooks();
  const old = { name: "ask_gemini", description: "old" };
  const current = { ...old, description: "new" };
  const diag = { name: "hindsight_diagnose" };
  const other = { name: "read" };
  const history = [
    { role: "system", toolsAdded: [other, old, diag] },
    { role: "assistant", content: [{ type: "toolCall", name: old.name, arguments: {} }] },
    { role: "toolResult", toolName: old.name, content: "keep" },
    { role: "system", toolsRemoved: [old, diag, other] },
    { role: "system", sections: { foo: "keep" }, toolsAdded: [current] },
  ];
  const copy = structuredClone(history);
  const project = messages => context_with_system({ messages }, {}).messages;
  for (const active of [true, false]) {
    const messages = active ? history : [...history, { role: "system", toolsRemoved: [current] }];
    const request = project(messages);
    assert.deepEqual(request.flatMap(m => m.toolsAdded ?? []), active ? [other, current] : [other]);
    assert.deepEqual(request.flatMap(m => m.toolsRemoved ?? []), [other]);
    assert.deepEqual(request.slice(1, 3), history.slice(1, 3));
    assert.deepEqual(request[4].sections, history[4].sections);
  }
  assert.deepEqual(history, copy);
});

const notice = "<hindsight_pages>\n- No pages in this bank: skip page/initiative tools.\nNo pages yet — Hindsight is still learning this project; they'll appear as it processes.\nA short reminder of these tools is re-injected for you periodically as things change.\n</hindsight_pages>";
const actual = notice.replace(/No pages yet[^\n]*/, "1 page covers this project");
const memory = "<hindsight_memory>\nKeep whitespace, even No pages yet — inside memory.\n</hindsight_memory>";
const pinned = "<hindsight_session_context>Keep me</hindsight_session_context>";
const custom = content => ({ role: "custom", customType: "hindsight", content, display: false });
const head = { role: "system", sections: { base: "keep" }, toolsAdded: [{ name: "read" }] };

test("only Hindsight's empty first block is removed, including after a second injection", () => {
  const { context_with_system } = loadHooks();
  const unaffected = [
    custom(actual + "\n\n" + memory), custom(memory), custom(notice.slice(0, -1)),
    { ...custom(notice), customType: "someone-else" }, { role: "user", content: notice },
    { role: "system", sections: { update: "keep" }, toolsRemoved: [{ name: "read" }] },
    { role: "toolResult", content: [{ type: "text", text: notice }] },
  ];
  const messages = [head, custom(notice), ...unaffected, custom(notice + "\n\n" + pinned + "\n\n" + memory)];
  const original = structuredClone(messages);
  for (const id of ["gemini-4-neon", "gpt-6.3-astra", undefined]) {
    const ctx = { model: id && { id } };
    const request = context_with_system({ messages }, ctx).messages;
    assert.deepEqual(request.slice(1), [...unaffected, custom(pinned + "\n\n" + memory)]);
    assert.deepEqual(request[0].toolsAdded, head.toolsAdded);
    assert.equal(Boolean(request[0].sections.model_instructions), id === "gpt-6.3-astra");
    assert.deepEqual(messages, original);
  }
  assert.equal(context_with_system({ messages: [head, ...unaffected] }, { model: { id: "gemini-4-neon" } }), undefined);
});
