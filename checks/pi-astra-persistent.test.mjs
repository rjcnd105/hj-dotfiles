import assert from "node:assert/strict";
import test from "node:test";
import persistent from "../files/workspace/.config/pi/extensions/astra-persistent.js";

const astra = { provider: "openai-codex", id: "gpt-6.3-astra" };
const sol = { ...astra, id: "gpt-6.2-sol" };

function session(branch = [], id = "original") {
  const events = new Map();
  const prompts = [];
  const ctx = {
    model: astra,
    isIdle: () => true,
    hasPendingMessages: () => false,
    sessionManager: { getBranch: () => branch, getSessionId: () => id },
    ui: {
      setStatus(_key, text) { ctx.status = text; },
      notify(text) { ctx.notification = text; },
    },
  };
  const emit = (name, data = {}) => events.get(name)?.(data, ctx);
  persistent({
    on(name, handler) {
      events.set(name, handler);
      return () => events.delete(name);
    },
    registerTool(tool) { ctx.clock = tool; },
    getActiveTools: () => ctx.clock?.exposure === "model-only" ? [ctx.clock.name] : [],
    registerCommand(name, { handler }) {
      assert.equal(name, "persistent");
      ctx.command = args => handler(args, ctx);
    },
    sendUserMessage(text) { prompts.push(text); },
    appendEntry(customType, data) { branch.push({ type: "custom", customType, data }); },
  });
  emit("session_start");
  return {
    ctx, branch, emit, prompts,
    select(model) { ctx.model = model; emit("model_select", { model }); },
    request(overrides) {
      const payload = { model: astra.id, input: [{ role: "user", content: "task" }], ...overrides };
      return emit("before_provider_request", { payload });
    },
  };
}

test("opt-in is exact, pauses on other models and never sends busy or unsupported tasks", () => {
  const { ctx, branch, select, prompts, request } = session();
  assert.equal(ctx.clock, undefined);
  ctx.command("status");
  assert.match(ctx.notification, /off/);
  ctx.isIdle = () => false;
  assert.equal(request(), undefined);
  ctx.command("busy task");
  ctx.isIdle = () => true;
  ctx.command("do this");
  assert.deepEqual(prompts, ["do this"]);
  assert.equal(ctx.clock.exposure, "model-only");
  assert.equal(request(), undefined); // idle cache warming
  ctx.isIdle = () => false;
  ctx.command("off");
  assert.equal(request().reasoning.effort, "disabled");
  assert.equal(request({ model: sol.id }), undefined);
  for (const model of [sol, { ...astra, provider: "openai" }, { ...astra, id: astra.id + "-healthcare" }, undefined]) {
    select(model);
    assert.equal(ctx.status, undefined);
    assert.equal(ctx.clock.exposure, "hidden");
    ctx.command("status");
    assert.match(ctx.notification, /paused/);
    assert.equal(request(), undefined);
    ctx.isIdle = () => true;
    ctx.command("unsupported task");
    ctx.isIdle = () => false;
  }
  assert.deepEqual(prompts, ["do this"]);
  assert.equal(branch.length, 1);
  select(astra);
  assert.match(ctx.status, /Persistent/);
  ctx.isIdle = () => true;
  ctx.command("");
  ctx.isIdle = () => false;
  assert.equal(request(), undefined);
});

test("only the current session branch resumes, including after compaction", () => {
  const { ctx, branch, emit } = session();
  ctx.command("on");
  ctx.command("on");
  assert.equal(branch.length, 1);
  branch.push({ type: "compaction" });
  assert.match(session(branch).ctx.status, /Persistent/);
  assert.equal(session(branch, "fork").ctx.status, undefined);
  ctx.command("off");
  assert.equal(session(branch).ctx.status, undefined);
  branch.pop();
  emit("session_tree");
  assert.match(ctx.status, /Persistent/);
  branch.length = 0;
  emit("session_tree");
  assert.equal(ctx.status, undefined);
});

test("request-only deadline survives tools, renews at 12h and resets on settle", t => {
  const { ctx, request, emit } = session();
  const start = Date.parse("2026-12-10T12:00:00Z");
  const now = t.mock.method(Date, "now", () => start);
  ctx.command("on");
  ctx.isIdle = () => false;
  const original = {
    reasoning: { effort: "high", summary: "auto" }, service_tier: "priority",
    input: [
      { role: "developer", content: "<model_instructions>keep</model_instructions>" },
      { role: "user", content: "task" },
      { type: "configuration_update", reasoning: { effort: "max", summary: "auto" } },
      { type: "configuration_update", tools: [] },
    ],
  };
  const before = structuredClone(original);
  const first = request(original);
  assert.deepEqual(first.reasoning, { effort: "disabled", summary: "auto" });
  assert.equal(first.service_tier, "priority");
  assert.deepEqual(first.input.slice(0, 2), before.input.slice(0, 2));
  assert.equal(first.input[2].role, "developer");
  assert.match(first.input[2].content, /2026-12-11T12:00:00.000Z/);
  assert.deepEqual(first.input[3].reasoning, first.reasoning);
  assert.deepEqual(first.input[4], before.input[3]);
  assert.deepEqual(original, before);

  const withResult = { input: [...original.input, { type: "function_call_output", output: "ok" }] };
  now.mock.mockImplementation(() => start + 12 * 3600_000 - 1);
  assert.deepEqual(request(withResult).input.slice(0, -1), first.input);
  now.mock.mockImplementation(() => start + 12 * 3600_000);
  assert.match(request(withResult).input[2].content, /2026-12-12T00:00:00.000Z/);
  emit("agent_settled", { aborted: true });
  now.mock.mockImplementation(() => start + 13 * 3600_000);
  assert.match(request().input[1].content, /2026-12-12T01:00:00.000Z/);
});

test("tool history exposes only the current clock and preserves unrelated tools and results", () => {
  const { ctx, emit, select } = session();
  ctx.command("on");
  const clock = { name: ctx.clock.name };
  const read = { name: "read" };
  const messages = [
    { role: "system", sections: { model_instructions: "keep" }, toolsAdded: [read, clock] },
    { role: "toolResult", toolName: clock.name, content: "utc" },
    { role: "system", toolsRemoved: [clock] },
    { role: "system", toolsAdded: [clock] },
  ];
  const before = structuredClone(messages);
  const scoped = () => emit("context_with_system", { messages })?.messages ?? messages;
  const declarations = () => scoped().flatMap(m => m.toolsAdded ?? []);
  assert.deepEqual(declarations(), [read, clock]);
  select(sol);
  assert.deepEqual(declarations(), [read]);
  assert.deepEqual(scoped().flatMap(m => m.toolsRemoved ?? []), []);
  assert.deepEqual(scoped()[0].sections, messages[0].sections);
  assert.deepEqual(scoped()[1], messages[1]);
  assert.deepEqual(messages, before);
});

test("clock reports UTC and long waits yield to steering and cancellation", { timeout: 1500 }, async () => {
  const { ctx, emit } = session();
  ctx.command("on");
  const clock = (seconds, signal) => ctx.clock.execute("id", { seconds }, signal, undefined, ctx);
  assert.match((await clock(0)).content[0].text, /Z$/);
  const pending = clock(30);
  emit("input", { streamingBehavior: "steer" });
  await pending;
  const cancel = new AbortController();
  const stopped = clock(30, cancel.signal);
  cancel.abort();
  await assert.rejects(stopped, { name: "AbortError" });
  ctx.hasPendingMessages = () => true;
  await clock(30);
  ctx.command("off");
  await assert.rejects(clock(0), /inactive/);
});
