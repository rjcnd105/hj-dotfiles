import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import {
  acquireLock,
  boundRecallQuery,
  dedupeBullets,
  isSkippablePrompt,
  rankMemoriesLocal,
  releaseLock,
  resolveConfigAndBank,
  tryLocalRecallForBank,
} from "../files/workspace/.local/scripts/hindsight-hook-wrapper.mjs";

const WRAPPER = fileURLToPath(
  new URL("../files/workspace/.local/scripts/hindsight-hook-wrapper.mjs", import.meta.url)
);

function runWrapper(args, stdinObj, envExtra) {
  return new Promise((resolve) => {
    const t0 = performance.now();
    const child = spawn(process.execPath, [WRAPPER, ...args], {
      env: { ...process.env, ...envExtra },
      stdio: ["pipe", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (d) => (stdout += d.toString("utf8")));
    child.stderr.on("data", (d) => (stderr += d.toString("utf8")));
    child.on("close", (code) => {
      resolve({ code, stdout, stderr, wallMs: performance.now() - t0 });
    });
    child.stdin.end(JSON.stringify(stdinObj));
  });
}

function startMockServer(handler) {
  return new Promise((resolve) => {
    const server = createServer(handler);
    server.listen(0, "127.0.0.1", () => {
      resolve({ server, port: server.address().port });
    });
  });
}

async function waitUntil(pred, timeoutMs = 4000) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    if (pred()) return true;
    await new Promise((r) => setTimeout(r, 30));
  }
  return false;
}

test("boundRecallQuery respects injectQueryMaxChars and token cap", () => {
  assert.equal(boundRecallQuery("abcdef", 3), "abc");
  const longKorean = "한".repeat(400);
  assert.equal(boundRecallQuery(longKorean).length, 166);
  assert.equal(boundRecallQuery(longKorean, 50).length, 50);
});

test("dedupeBullets normalizes whitespace and drops Turn-1 duplicates", () => {
  const delta = dedupeBullets(["Decision   A", "Decision B", "Decision B"], ["Decision A"]);
  assert.deepEqual(delta, ["Decision B"]);
});

test("rankMemoriesLocal matches Korean particles and camelCase identifiers accurately", () => {
  const items = [
    {
      text: "CompareSheet 백드롭 클릭 통과를 막으려면 popover 대신 inert 경계를 써야 한다.",
      entities: ["CompareSheet"],
      date: "2026-12-24",
      proofCount: 0,
    },
    {
      text: "XRayBlinkLab.bridge.ts 브리지 단차 1px 기준과 45도 단컷 정책.",
      entities: ["XRayBlinkLab"],
      date: "2026-12-24",
      proofCount: 0,
    },
    {
      text: "unrelated billing invoice note about stripe webhook",
      entities: [],
      date: "2026-01-01",
      proofCount: 0,
    },
  ];
  const r1 = rankMemoriesLocal(items, "백드롭을 클릭했을 때 CompareSheet 규칙이 뭐지?");
  assert.match(r1.bullets[0], /CompareSheet/);
  assert.ok(r1.strongMatches >= 2);

  const r2 = rankMemoriesLocal(items, "XRay 브리지 1px 단차 정책 알려줘");
  assert.match(r2.bullets[0], /XRayBlinkLab/);
  assert.ok(r2.strongMatches >= 3);
});

test("acquireLock enforces single-flight and reaps stale locks", () => {
  const dir = mkdtempSync(join(tmpdir(), "hs-lock-test-"));
  try {
    const lockDir = join(dir, "bank.lock");
    assert.equal(acquireLock(lockDir, 5000), true);
    assert.equal(acquireLock(lockDir, 5000), false);
    writeFileSync(join(lockDir, "owner.json"), JSON.stringify({ pid: 99999999, ts: Date.now() }));
    assert.equal(acquireLock(lockDir, 5000), true);
    releaseLock(lockDir);
    assert.equal(existsSync(lockDir), false);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("resolveConfigAndBank applies mapPathToBank and paths.disabled", () => {
  const dir = mkdtempSync(join(tmpdir(), "hs-cfg-test-"));
  try {
    const cfgFile = join(dir, "cfg.json");
    const repoDir = join(dir, "my-repo");
    const tmpSub = join(dir, "ignored");
    mkdirSync(repoDir);
    mkdirSync(tmpSub);
    writeFileSync(
      cfgFile,
      JSON.stringify({
        apiUrl: "http://127.0.0.1:9999",
        autoInject: "recall",
        mapPathToBank: { [repoDir]: "mapped-bank" },
        paths: { [tmpSub]: { disabled: true } },
      })
    );
    const prev = process.env.HINDSIGHT_CONFIG;
    process.env.HINDSIGHT_CONFIG = cfgFile;
    try {
      const ok = resolveConfigAndBank("claude-code", repoDir);
      assert.equal(ok.bankId, "mapped-bank");
      assert.equal(ok.cfg.disabled, false);

      const off = resolveConfigAndBank("claude-code", tmpSub);
      assert.equal(off.bankId, null);
      assert.equal(off.cfg.disabled, true);
    } finally {
      if (prev === undefined) delete process.env.HINDSIGHT_CONFIG;
      else process.env.HINDSIGHT_CONFIG = prev;
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("Step 1 E2E: single-flight SQL memories/list sync + zero-reranker high-conf Turn 1 + low-conf async semantic delta + 10-way burst + zero apiToken leak", async () => {
  const dir = mkdtempSync(join(tmpdir(), "hs-e2e-step1-"));
  const cacheDir = join(dir, "cache");
  const diagFile = join(dir, "diag.jsonl");
  const secretToken = "SUPER_SECRET_TEST_TOKEN_DO_NOT_LEAK";
  let listHits = 0;
  let recallHits = 0;

  const sampleItems = {
    world: [
      {
        text: "local-qa-ship must run next build via env-cmd -f .env.localhost.target to inject RETURN_COUNTRY=kr",
        entities: ["local-qa-ship", ".env.localhost.target"],
        date: "2026-12-24",
        fact_type: "world",
        state: "valid",
      },
      {
        text: "CompareSheet backdrop click-through fix requires modal inert boundary instead of popover=auto",
        entities: ["CompareSheet"],
        date: "2026-12-24",
        fact_type: "world",
        state: "valid",
      },
    ],
    experience: [
      {
        text: "Mac slowdown root cause was 1,520 accumulated processes causing kernel_task CPU spike",
        entities: ["kernel_task"],
        date: "2026-12-23",
        fact_type: "experience",
        state: "valid",
      },
      {
        text: "invalidated old rule must never appear",
        entities: ["local-qa-ship"],
        date: "2026-12-24",
        fact_type: "experience",
        state: "invalidated",
      },
    ],
  };

  const { server, port } = await startMockServer((req, res) => {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      if (req.url?.includes("/memories/list")) {
        listHits++;
        const u = new URL(req.url, "http://127.0.0.1");
        const t = u.searchParams.get("type") || "world";
        const items = sampleItems[t] || [];
        setTimeout(() => {
          res.writeHead(200, { "content-type": "application/json" });
          res.end(JSON.stringify({ items, total: items.length }));
        }, 40);
        return;
      }
      if (req.url?.includes("/memories/recall")) {
        recallHits++;
        setTimeout(() => {
          res.writeHead(200, { "content-type": "application/json" });
          res.end(
            JSON.stringify({
              results: [
                { text: "Semantic-only memory discovered by KURE-v3 vector search" },
              ],
            })
          );
        }, 120);
        return;
      }
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({}));
    });
  });

  try {
    const repoDir = join(dir, "demo-repo");
    mkdirSync(repoDir);
    const cfgFile = join(dir, "coding-agent.json");
    writeFileSync(
      cfgFile,
      JSON.stringify({
        apiUrl: `http://127.0.0.1:${port}`,
        apiToken: secretToken,
        autoInject: "recall",
        injectTimeoutMs: 5000,
        pageRefreshEveryTurns: 100000,
        recallOptions: { types: ["world", "experience"], budget: "low", max_tokens: 1000 },
        mapPathToBank: { [repoDir]: "demo-bank" },
      }),
      { mode: 0o600 }
    );

    const fakeDist = join(dir, "fake-dist");
    mkdirSync(fakeDist);
    writeFileSync(join(fakeDist, "claude-sessionstart-hook.js"), "process.stdout.write('{}');\n");

    const env = {
      HINDSIGHT_CONFIG: cfgFile,
      HINDSIGHT_PREFETCH_DIR: cacheDir,
      HINDSIGHT_DIAG_FILE: diagFile,
      HINDSIGHT_DIST_DIR: fakeDist,
      HINDSIGHT_LOCAL_CONF_SCORE: "2",
      HINDSIGHT_LOCAL_CONF_STRONG: "2",
    };

    // 1) 10 concurrent SessionStart calls -> single-flight bank SQL sync (2 list calls total: world + experience!)
    const ssOuts = await Promise.all(
      Array.from({ length: 10 }, (_, i) =>
        runWrapper(["claude", "session-start"], { session_id: `ss-${i}`, cwd: repoDir }, env)
      )
    );
    assert.ok(ssOuts.every((o) => o.code === 0));
    const bankWarm = await waitUntil(
      () => existsSync(join(cacheDir, "banks")) && readdirSync(join(cacheDir, "banks")).some((f) => f.endsWith(".index.json"))
    );
    assert.equal(bankWarm, true, "bank SQL index should be synced");
    assert.equal(listHits, 2, `expected exactly 2 SQL list calls (world+experience), got ${listHits}`);
    assert.equal(recallHits, 0, "SessionStart must NEVER call reranker /memories/recall");

    // 2) High-confidence Turn 1 -> prompt-specific match immediately, ZERO /memories/recall hit!
    const t1 = await runWrapper(
      ["claude", "prompt"],
      { session_id: "sess-hi", cwd: repoDir, prompt: "local-qa-ship .env.localhost.target rule?" },
      env
    );
    assert.equal(t1.code, 0);
    assert.ok(t1.wallMs < 350, `High-conf Turn 1 took ${t1.wallMs}ms`);
    const t1Json = JSON.parse(t1.stdout);
    assert.match(t1Json.hookSpecificOutput.additionalContext, /env-cmd -f \.env\.localhost\.target/);
    assert.doesNotMatch(t1Json.hookSpecificOutput.additionalContext, /invalidated old rule/);
    await new Promise((r) => setTimeout(r, 250));
    assert.equal(recallHits, 0, "high-confidence match must not call homelab reranker");

    // 3) Low-confidence abstract prompt -> instant Turn 1 + async semantic augmentation on Turn 2!
    const low1 = await runWrapper(
      ["claude", "prompt"],
      { session_id: "sess-low", cwd: repoDir, prompt: "completely abstract synonym question with zero shared tokens" },
      env
    );
    assert.equal(low1.code, 0);
    assert.ok(low1.wallMs < 350);
    const refinedArrived = await waitUntil(() => {
      const sdir = join(cacheDir, "sessions");
      return existsSync(sdir) && readdirSync(sdir).some((f) => f.endsWith(".refined.json"));
    });
    assert.equal(refinedArrived, true, "low-confidence prompt should trigger async semantic delta");
    assert.equal(recallHits, 1);

    const low2 = await runWrapper(
      ["claude", "prompt"],
      { session_id: "sess-low", cwd: repoDir, prompt: "follow-up" },
      env
    );
    assert.equal(low2.code, 0);
    assert.match(JSON.parse(low2.stdout).hookSpecificOutput.additionalContext, /KURE-v3 vector search/);

    // 4) 10-way concurrent burst on warm index -> ALL 10 get prompt-specific memory in <350ms, ZERO server hits!
    const hitsBeforeBurst = listHits + recallHits;
    const burstOuts = await Promise.all(
      Array.from({ length: 10 }, (_, i) =>
        runWrapper(
          ["claude", "prompt"],
          {
            session_id: `burst-${i}`,
            cwd: repoDir,
            prompt: i % 2 === 0 ? "CompareSheet backdrop popover rule" : "local-qa-ship .env.localhost.target",
          },
          env
        )
      )
    );
    assert.ok(burstOuts.every((o) => o.code === 0));
    assert.match(burstOuts[0].stdout, /CompareSheet backdrop/);
    assert.match(burstOuts[1].stdout, /env-cmd -f/);
    await new Promise((r) => setTimeout(r, 200));
    assert.equal(listHits + recallHits, hitsBeforeBurst, "10-agent warm burst must incur 0 server calls");

    // 5) Security audit: zero occurrences of secretToken anywhere on disk
    const scanFiles = (root) => {
      if (!existsSync(root)) return;
      for (const entry of readdirSync(root)) {
        const full = join(root, entry);
        const st = statSync(full);
        if (st.isDirectory()) scanFiles(full);
        else assert.equal(readFileSync(full, "utf8").includes(secretToken), false, `leaked in ${full}`);
      }
    };
    scanFiles(cacheDir);
    if (existsSync(diagFile)) {
      assert.equal(readFileSync(diagFile, "utf8").includes(secretToken), false, "leaked in diag");
    }
  } finally {
    server.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

test("Step 2 E2E: async Stop returns immediately, coalesces rapid turns per session, serializes per bank (maxConcurrent=1)", async () => {
  const dir = mkdtempSync(join(tmpdir(), "hs-e2e-step2-"));
  const cacheDir = join(dir, "cache");
  const diagFile = join(dir, "diag.jsonl");
  const logFile = join(dir, "stop-worker.jsonl");
  const activeFile = join(dir, "active-count.txt");
  writeFileSync(activeFile, "0");

  // Fake official claude-stop-hook.js that records concurrency & takes 120ms per retain
  const fakeDist = join(dir, "fake-dist");
  mkdirSync(fakeDist);
  writeFileSync(
    join(fakeDist, "claude-stop-hook.js"),
    `
    const fs = require("fs");
    const raw = fs.readFileSync(0, "utf8");
    const ev = JSON.parse(raw);
    const activePath = ${JSON.stringify(activeFile)};
    const logPath = ${JSON.stringify(logFile)};
    const cur = Number(fs.readFileSync(activePath, "utf8")) + 1;
    fs.writeFileSync(activePath, String(cur));
    fs.appendFileSync(logPath, JSON.stringify({ phase: "start", session: ev.session_id, turn: ev.turn, active: cur }) + "\\n");
    setTimeout(() => {
      const after = Math.max(0, Number(fs.readFileSync(activePath, "utf8")) - 1);
      fs.writeFileSync(activePath, String(after));
      fs.appendFileSync(logPath, JSON.stringify({ phase: "end", session: ev.session_id, turn: ev.turn }) + "\\n");
    }, 120);
    `
  );

  const repoDir = join(dir, "demo-repo");
  mkdirSync(repoDir);
  const cfgFile = join(dir, "coding-agent.json");
  writeFileSync(
    cfgFile,
    JSON.stringify({
      apiUrl: "http://127.0.0.1:9",
      apiToken: "unused-in-mock",
      autoInject: "recall",
      retainSessions: true,
      mapPathToBank: { [repoDir]: "stop-demo-bank" },
    }),
    { mode: 0o600 }
  );

  const transcript = join(dir, "t.jsonl");
  writeFileSync(transcript, "{}\n");

  const env = {
    HINDSIGHT_CONFIG: cfgFile,
    HINDSIGHT_PREFETCH_DIR: cacheDir,
    HINDSIGHT_DIAG_FILE: diagFile,
    HINDSIGHT_DIST_DIR: fakeDist,
    HINDSIGHT_SKIP_POST_RETAIN_SYNC: "1",
  };

  try {
    // 5 distinct sessions concurrently + 4 rapid sequential turns on same session "s-coal" = 9 Stop hook calls
    const distinctPayloads = Array.from({ length: 5 }, (_, i) => ({
      session_id: `s-${i}`,
      cwd: repoDir,
      transcript_path: transcript,
      turn: 1,
    }));

    const t0 = performance.now();
    const coalSeq = (async () => {
      const res = [];
      for (const turn of [1, 2, 3, 4]) {
        res.push(
          await runWrapper(
            ["claude", "stop"],
            { session_id: "s-coal", cwd: repoDir, transcript_path: transcript, turn },
            env
          )
        );
      }
      return res;
    })();
    const [distinctOuts, coalOuts] = await Promise.all([
      Promise.all(distinctPayloads.map((p) => runWrapper(["claude", "stop"], p, env))),
      coalSeq,
    ]);
    const outs = [...distinctOuts, ...coalOuts];
    const clientBurstWall = performance.now() - t0;

    assert.ok(outs.every((o) => o.code === 0));
    assert.ok(clientBurstWall < 500, `9 concurrent Stop calls must return immediately, took ${clientBurstWall}ms`);

    // Wait for serialized worker to drain all 6 unique sessions
    const drained = await waitUntil(() => {
      if (!existsSync(logFile)) return false;
      const lines = readFileSync(logFile, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
      const ends = lines.filter((e) => e.phase === "end");
      const uniqueSessions = new Set(ends.map((e) => e.session));
      return uniqueSessions.size === 6;
    }, 5000);
    assert.equal(drained, true, "all 6 unique sessions should finish draining asynchronously");

    // Wait a beat and verify max concurrency == 1 and rapid turns coalesced (< 9 total executions)
    await new Promise((r) => setTimeout(r, 200));
    const events = readFileSync(logFile, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
    const starts = events.filter((e) => e.phase === "start");
    const maxActive = Math.max(...starts.map((e) => e.active));
    assert.equal(maxActive, 1, `per-bank Stop worker must serialize retains (maxActive=${maxActive})`);
    assert.ok(starts.length < 9, `expected coalescing of 4 rapid s-coal turns (<9 runs), got ${starts.length}`);
    const coalRuns = starts.filter((e) => e.session === "s-coal");
    assert.equal(coalRuns.at(-1).turn, 4, "coalesced session must retain the latest turn");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("Step 3: isSkippablePrompt filters machine/trivial prompts without false positives on real technical questions", () => {
  assert.equal(isSkippablePrompt('<hc from="t7jn reviewer">[S55 r1 settled]</hc>'), true);
  assert.equal(isSkippablePrompt("[PO Digest #afb728 · 0 actionable]"), true);
  assert.equal(isSkippablePrompt("Decision: inbox.H21-1"), true);
  assert.equal(isSkippablePrompt("계속"), true);
  assert.equal(isSkippablePrompt("continue"), true);
  assert.equal(isSkippablePrompt("진행해줘."), true);
  assert.equal(isSkippablePrompt("/compact"), true);

  // Real technical prompts (even short ones!) must NOT be skipped
  assert.equal(isSkippablePrompt("tsc 에러?"), false);
  assert.equal(isSkippablePrompt("443 왜죽음?"), false);
  assert.equal(isSkippablePrompt("GenUI 비교 시트 백드롭 클릭 통과 규칙 알려줘"), false);
  assert.equal(isSkippablePrompt("fix src/main.rs"), false);
});

test("Step 3 E2E: skipped machine prompt preserves Turn-1 state for next real prompt, fast SessionStart skips listPages, pi shared helper works", async () => {
  const dir = mkdtempSync(join(tmpdir(), "hs-e2e-step3-"));
  const cacheDir = join(dir, "cache");
  const diagFile = join(dir, "diag.jsonl");
  let listHits = 0;
  let recallHits = 0;

  const { server, port } = await startMockServer((req, res) => {
    if (req.url?.includes("/memories/list")) {
      listHits++;
      res.writeHead(200, { "content-type": "application/json" });
      res.end(
        JSON.stringify({
          total: 1,
          items: [
            {
              text: "local-qa-ship requires env-cmd -f .env.localhost.target for RETURN_COUNTRY=kr",
              entities: ["local-qa-ship", ".env.localhost.target"],
              date: "2026-12-24",
              fact_type: "world",
              state: "valid",
            },
          ],
        })
      );
      return;
    }
    if (req.url?.includes("/memories/recall")) recallHits++;
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ results: [] }));
  });

  try {
    const repoDir = join(dir, "repo");
    mkdirSync(repoDir);
    const cfgFile = join(dir, "coding-agent.json");
    writeFileSync(
      cfgFile,
      JSON.stringify({
        apiUrl: `http://127.0.0.1:${port}`,
        apiToken: "test-tok",
        autoInject: "recall",
        autoSeed: false,
        manageBankConfig: false,
        pageRefreshEveryTurns: 100000,
        injectQueryMaxChars: 300,
        toolGuideExtra: "- No pages.",
        recallOptions: { types: ["world"], budget: "low", max_tokens: 1000 },
        mapPathToBank: { [repoDir]: "step3-bank" },
      }),
      { mode: 0o600 }
    );

    const env = {
      HINDSIGHT_CONFIG: cfgFile,
      HINDSIGHT_PREFETCH_DIR: cacheDir,
      HINDSIGHT_DIAG_FILE: diagFile,
      HINDSIGHT_DIST_DIR: join(dir, "nonexistent-dist"), // proves fast SessionStart doesn't even spawn official dist!
      HINDSIGHT_LOCAL_CONF_SCORE: "1",
      HINDSIGHT_LOCAL_CONF_STRONG: "2",
    };

    // 1) Fast SessionStart returns official JSON immediately without spawning dist or listPages
    const ss = await runWrapper(["claude", "session-start"], { session_id: "s3", cwd: repoDir, source: "startup" }, env);
    assert.equal(ss.code, 0);
    const ssJson = JSON.parse(ss.stdout);
    assert.match(ssJson.systemMessage, /step3-bank/);
    assert.match(ssJson.hookSpecificOutput.additionalContext, /<hindsight_pages>/);
    assert.equal(
      await waitUntil(
        () =>
          existsSync(join(cacheDir, "banks")) &&
          readdirSync(join(cacheDir, "banks")).some((f) => f.endsWith(".index.json"))
      ),
      true
    );

    // 2) Machine prompt on Turn 1 -> skipped, empty stdout, 0 recall hits!
    const m1 = await runWrapper(
      ["claude", "prompt"],
      { session_id: "s3", cwd: repoDir, prompt: '<hc from="t7jn">done</hc>' },
      env
    );
    assert.equal(m1.code, 0);
    assert.equal(m1.stdout, "");
    assert.equal(recallHits, 0);

    // 3) Next REAL prompt in the SAME session STILL gets full Turn-1 memory!
    const real1 = await runWrapper(
      ["claude", "prompt"],
      { session_id: "s3", cwd: repoDir, prompt: "local-qa-ship .env.localhost.target rule?" },
      env
    );
    assert.equal(real1.code, 0);
    assert.match(JSON.parse(real1.stdout).hookSpecificOutput.additionalContext, /RETURN_COUNTRY=kr/);
    assert.equal(recallHits, 0);

    // 4) Pi shared helper reuses the exact same synced bank index in-process!
    const prevDir = process.env.HINDSIGHT_PREFETCH_DIR;
    const prevScore = process.env.HINDSIGHT_LOCAL_CONF_SCORE;
    const prevStrong = process.env.HINDSIGHT_LOCAL_CONF_STRONG;
    process.env.HINDSIGHT_PREFETCH_DIR = cacheDir;
    process.env.HINDSIGHT_LOCAL_CONF_SCORE = "1";
    process.env.HINDSIGHT_LOCAL_CONF_STRONG = "2";
    try {
      const piBlock = tryLocalRecallForBank("step3-bank", "local-qa-ship .env.localhost.target", {}, "pi", repoDir);
      assert.match(piBlock || "", /RETURN_COUNTRY=kr/);
      assert.equal(tryLocalRecallForBank("step3-bank", "계속", {}, "pi", repoDir), null);
    } finally {
      if (prevDir === undefined) delete process.env.HINDSIGHT_PREFETCH_DIR;
      else process.env.HINDSIGHT_PREFETCH_DIR = prevDir;
      if (prevScore === undefined) delete process.env.HINDSIGHT_LOCAL_CONF_SCORE;
      else process.env.HINDSIGHT_LOCAL_CONF_SCORE = prevScore;
      if (prevStrong === undefined) delete process.env.HINDSIGHT_LOCAL_CONF_STRONG;
      else process.env.HINDSIGHT_LOCAL_CONF_STRONG = prevStrong;
    }
  } finally {
    server.close();
    rmSync(dir, { recursive: true, force: true });
  }
});
