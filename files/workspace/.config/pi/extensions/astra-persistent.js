import { setTimeout as wait } from "node:timers/promises";

const KEY = "astra-persistent";
const MODEL = "gpt-6.3-astra";
const HALF_DAY = 12 * 60 * 60 * 1000;

const CLOCK = {
  name: "persistent_clock",
  description: "Get UTC time (seconds: 0) or wait before checking pending work. A steering message interrupts the wait.",
  parameters: {
    type: "object", required: ["seconds"], additionalProperties: false,
    properties: { seconds: { type: "integer", minimum: 0, maximum: HALF_DAY / 1000 } },
  },
};

async function waitForWork(pi, seconds, signal) {
  const wake = new AbortController();
  const unsubscribe = pi.on("input", event => {
    if (event.streamingBehavior === "steer") wake.abort();
  });
  try {
    await wait(seconds * 1000, undefined, {
      signal: signal ? AbortSignal.any([signal, wake.signal]) : wake.signal,
    });
  } catch (error) {
    if (!wake.signal.aborted || signal?.aborted) throw error;
  } finally {
    unsubscribe();
  }
}

function supports(model) {
  return model?.provider === "openai-codex" && model.id === MODEL;
}

// Codex's Persistent preset is a client policy plus the wire effort "disabled".
// Keep it out of Pi's transcript, saved thinking levels and other providers.
function persistentRequest(payload, start) {
  const guidance = {
    role: "developer",
    content: `<persistent_mode>
Work through the user's authorized task until it is complete and verified, a stopping condition is met, or progress genuinely requires user input.
Track outstanding work across tool calls, try alternative approaches after failures, and follow pending work through to a result. Before finishing, do any remaining useful in-scope checks.
Respect the user's limits and approvals. Don't invent extra work or wait out the budget.
The rolling 24-hour budget starts at ${new Date(start).toISOString()}. The task deadline is ${new Date(start + 2 * HALF_DAY).toISOString()}.
</persistent_mode>`,
  };
  // Pi replays thinking-level changes after the initial effort. A later one
  // must not silently undo Persistent on a tool continuation.
  const input = payload.input.map(item =>
    item.type === "configuration_update" && item.reasoning && "effort" in item.reasoning
      ? { ...item, reasoning: { ...item.reasoning, effort: "disabled" } }
      : item);
  // Keep the prefix stable over tool calls, including WebSocket continuations.
  const user = input.findLastIndex(item => item.role === "user");
  input.splice(user < 0 ? input.length : user + 1, 0, guidance);
  return { ...payload, input, reasoning: { ...payload.reasoning, effort: "disabled" } };
}

export default function (pi) {
  let enabled = false;
  let active = false;
  let start;

  function sync(ctx, model = ctx.model) {
    const next = enabled && supports(model);
    if (next === active) return;
    active = next;
    start = undefined;
    ctx.ui.setStatus(KEY, active ? "Astra Persistent" : undefined);
    pi.registerTool({
      ...CLOCK,
      label: "Persistent clock",
      exposure: active ? "model-only" : "hidden",
      async execute(_id, { seconds }, signal, _update, ctx) {
        if (!active || !supports(ctx.model)) throw new Error("Persistent is inactive");
        if (seconds && !ctx.hasPendingMessages()) await waitForWork(pi, seconds, signal);
        return { content: [{ type: "text", text: new Date().toISOString() }], details: {} };
      },
    });
  }

  function restore(_event, ctx) {
    const saved = ctx.sessionManager.getBranch().findLast(e => e.type === "custom" && e.customType === KEY);
    // Forked sessions copy the parent's entries but have a new session ID.
    enabled = saved?.data?.enabled === true && saved.data.sessionId === ctx.sessionManager.getSessionId();
    sync(ctx);
  }

  pi.on("session_start", restore);
  pi.on("session_tree", restore);
  pi.on("model_select", ({ model }, ctx) => sync(ctx, model));
  pi.on("agent_settled", () => { start = undefined; });

  pi.registerCommand("persistent", {
    description: "GPT-6.3 Astra (Codex): /persistent [on|off|status|작업 내용]",
    handler(args, ctx) {
      const arg = args.trim();
      const action = arg.toLowerCase();
      const status = () => ctx.ui.notify(`Persistent: ${active ? "on" : enabled ? "paused" : "off"}`, "info");
      if (action === "status") return status();
      if (!ctx.isIdle()) return ctx.ui.notify("작업을 중지한 뒤 모드를 변경하세요.", "warning");
      const next = action ? action !== "off" : !enabled;
      if (next && !supports(ctx.model)) {
        return ctx.ui.notify(`openai-codex/${MODEL}에서만 사용할 수 있습니다.`, "warning");
      }
      if (next !== enabled) {
        pi.appendEntry(KEY, { enabled: next, sessionId: ctx.sessionManager.getSessionId() });
        enabled = next;
        sync(ctx);
      }
      status();
      if (arg && action !== "on" && action !== "off") pi.sendUserMessage(arg);
    },
  });

  // Pi replays old tool patches across model changes. Keep only the latest
  // active clock declaration, never editing actual calls or their results.
  pi.on("context_with_system", ({ messages }, ctx) => {
    let keep = active && supports(ctx.model) && pi.getActiveTools().includes(CLOCK.name);
    let filtered;
    for (let i = messages.length - 1; i >= 0; i--) {
      const message = messages[i];
      if (message.role !== "system") continue;
      for (const field of ["toolsAdded", "toolsRemoved"]) {
        const tools = message[field];
        if (!tools?.some(t => t.name === CLOCK.name)) continue;
        if (field === "toolsAdded" && keep) {
          keep = false;
          continue;
        }
        filtered ??= messages.slice();
        filtered[i] = { ...filtered[i], [field]: tools.filter(t => t.name !== CLOCK.name) };
      }
    }
    if (filtered) return { messages: filtered };
  });

  pi.on("before_provider_request", ({ payload }, ctx) => {
    if (!active || !supports(ctx.model) || ctx.isIdle() || payload?.model !== MODEL || !Array.isArray(payload.input)) return;
    const now = Date.now();
    if (start === undefined || now - start >= HALF_DAY) start = now;
    return persistentRequest(payload, start);
  });
}
