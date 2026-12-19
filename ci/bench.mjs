// Reproducible benchmark for a built bun, aimed at a small gateway-ish workload.
//
// Why this file exists: the performance numbers in README.md used to come from
// hand-run commands that nobody could repeat, so every claim ("core2 is
// slower", "upstream regressed 40%") was unfalsifiable. This runs the same
// bytes of work on any bun binary and prints a table you can diff.
//
// Usage (on the target machine, ideally pinned to one core):
//
//   taskset -c 0 bun ci/bench.mjs                       # 5 rounds, table
//   taskset -c 0 bun ci/bench.mjs --rounds=7 --json     # machine-readable
//   bun ci/bench.mjs --label="pgo x86-64" --json > pgo.json
//
// Every phase is sized to be a few ms to a few hundred ms so a full run costs
// seconds, not minutes: the machine this targets has two 2.4 GHz cores.
//
// Reading the output: `median` is what to compare between binaries. `best`
// shows the floor a quiet machine can hit (it is what the old README table
// used), and a large gap between the two means the run was noisy.
//
// `cpu` is the same phase measured in process CPU time (user+sys) instead of
// wall clock. On a two-core desktop that is busy with a browser and an editor,
// wall clock moves by +-13% between two runs of the SAME binary (measured with
// ci/bench-ab.mjs on itself); CPU time barely moves. Prefer `cpu` when the
// numbers matter and treat a wall-clock delta under ~10% as noise.

import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const argv = Bun.argv.slice(2);
const flag = (name, fallback) => {
  const hit = argv.find(a => a === `--${name}` || a.startsWith(`--${name}=`));
  if (!hit) return fallback;
  return hit.includes("=") ? hit.slice(hit.indexOf("=") + 1) : true;
};

const rounds = Number(flag("rounds", 5));
const label = String(flag("label", `march=${process.arch === "x64" ? "x86-64" : process.arch}`));
const asJson = Boolean(flag("json", false));
const startupRuns = Number(flag("startup-runs", 7));

if (!Number.isFinite(rounds) || rounds < 1) {
  console.error("--rounds must be a positive integer");
  process.exit(2);
}

// ── workload ────────────────────────────────────────────────────────────────
// Each phase returns a number that is summed and printed, so the optimiser and
// the JIT cannot delete the work as dead code.
const phases = [];
const phase = (name, fn) => phases.push({ name, fn });

const item = i => ({
  id: i,
  name: `条目-${i}-测试🙂`,
  tags: ["alpha", "beta", "gamma"],
  nested: { n: i * 1.5, ok: i % 3 === 0, s: "x".repeat(i % 40) },
});
const bigDoc = { items: Array.from({ length: 400 }, (_, i) => item(i)) };
const bigJson = JSON.stringify(bigDoc);
const mixedText = "中文压力测试 ".repeat(2000) + "🙂🙃".repeat(500);
const payload = Buffer.from(mixedText);
const scratch = mkdtempSync(join(tmpdir(), "bun-bench-"));
const filePath = join(scratch, "doc.json");

phase("json", () => {
  let sink = 0;
  for (let i = 0; i < 30; i++) {
    const text = JSON.stringify(bigDoc);
    const back = JSON.parse(text);
    sink += back.items.length + text.length;
  }
  return sink;
});

phase("utf8", () => {
  let sink = 0;
  for (let i = 0; i < 40; i++) {
    const bytes = new TextEncoder().encode(mixedText);
    const text = new TextDecoder().decode(bytes);
    sink += text.length + bytes.length;
  }
  return sink;
});

phase("regex", () => {
  const re = /[\u4e00-\u9fa5]+/gu;
  let sink = 0;
  for (let i = 0; i < 40; i++) sink += (mixedText.match(re) || []).length;
  return sink;
});

phase("sha256", () => {
  let sink = 0;
  for (let i = 0; i < 60; i++) sink += new Bun.CryptoHasher("sha256").update(payload).digest("hex").length;
  return sink;
});

phase("base64", () => {
  let sink = 0;
  for (let i = 0; i < 60; i++) sink += Buffer.from(payload).toString("base64").length;
  return sink;
});

phase("hash", () => {
  let sink = 0;
  for (let i = 0; i < 3600; i++) sink += Number(Bun.hash(payload) & 0xffn);
  return sink;
});

phase("sort", () => {
  const values = new Float64Array(200000);
  for (let i = 0; i < values.length; i++) values[i] = (i * 2654435761) % 9973;
  values.sort();
  let acc = 0;
  for (let i = 0; i < values.length; i += 97) acc += values[i];
  return Math.round(acc);
});

phase("jit", () => {
  let acc = 0;
  for (let round = 0; round < 2; round++) {
    for (let i = 1; i <= 1_000_000; i++) acc += (i * 2654435761) % 9973;
  }
  const fib = n => (n < 2 ? n : fib(n - 1) + fib(n - 2));
  return acc + fib(20);
});

phase("fileio", () => {
  let sink = 0;
  for (let i = 0; i < 40; i++) {
    writeFileSync(filePath, bigJson);
    sink += readFileSync(filePath, "utf8").length;
  }
  return sink;
});

// One HTTP round trip through bun's server + fetch stack, like a gateway does.
// Kept as one constant-size batch: port setup dominates anything smaller.
async function httpPhase() {
  const server = Bun.serve({
    port: 0,
    fetch(req) {
      return new Response(JSON.stringify({ path: new URL(req.url).pathname, ok: true }));
    },
  });
  try {
    let sink = 0;
    for (let i = 0; i < 60; i++) {
      const response = await fetch(`http://127.0.0.1:${server.port}/probe/${i}`);
      sink += (await response.json()).path.length;
    }
    return sink;
  } finally {
    server.stop(true);
  }
}

// Cold start: a fresh process per sample, the latency a tray app or a cron job
// actually pays. Measured outside the in-process phases so it cannot be warmed.
function measureStartup() {
  const self = process.execPath;
  const samples = [];
  for (let i = 0; i < startupRuns; i++) {
    const started = Bun.nanoseconds();
    const child = Bun.spawnSync([self, "-e", "0"], { stdout: "ignore", stderr: "ignore" });
    if (child.exitCode !== 0) {
      console.error(`startup probe exited ${child.exitCode}`);
      process.exit(2);
    }
    samples.push((Bun.nanoseconds() - started) / 1e6);
  }
  return samples;
}

const cpuMs = () => {
  const { user, system } = process.cpuUsage();
  return (user + system) / 1000;
};

const median = xs => {
  const sorted = [...xs].sort((a, b) => a - b);
  const mid = sorted.length >> 1;
  return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
};
const best = xs => Math.min(...xs);
const fmt = ms => (ms < 10 ? ms.toFixed(2) : ms < 100 ? ms.toFixed(1) : ms.toFixed(0));

// ── run ─────────────────────────────────────────────────────────────────────
// One warmup pass over every phase: the old hand-run numbers were taken on a
// warm process, and without this the first round carries all the JIT warmup.
for (const { fn } of phases) await fn();
await httpPhase();

const samples = new Map(phases.map(({ name }) => [name, []]));
const cpuSamples = new Map(phases.map(({ name }) => [name, []]));
samples.set("http", []);
cpuSamples.set("http", []);
const roundTotals = [];
const roundCpuTotals = [];

for (let round = 1; round <= rounds; round++) {
  let total = 0;
  let cpuTotal = 0;
  for (const { name, fn } of phases) {
    const cpuStarted = cpuMs();
    const started = performance.now();
    const sink = await fn();
    const elapsed = performance.now() - started;
    const cpuElapsed = cpuMs() - cpuStarted;
    if (typeof sink !== "number" || !Number.isFinite(sink)) throw new Error(`${name} returned ${sink}`);
    samples.get(name).push(elapsed);
    cpuSamples.get(name).push(cpuElapsed);
    total += elapsed;
    cpuTotal += cpuElapsed;
  }
  const cpuStarted = cpuMs();
  const started = performance.now();
  await httpPhase();
  const httpElapsed = performance.now() - started;
  const httpCpu = cpuMs() - cpuStarted;
  samples.get("http").push(httpElapsed);
  cpuSamples.get("http").push(httpCpu);
  total += httpElapsed;
  cpuTotal += httpCpu;
  roundTotals.push(total);
  roundCpuTotals.push(cpuTotal);
  if (!asJson) console.error(`round ${round}/${rounds}: ${fmt(total)} ms wall, ${fmt(cpuTotal)} ms cpu`);
}

const startup = measureStartup();
const phaseReport = (name, wall, cpu) => ({
  name,
  median: median(wall),
  best: best(wall),
  samples: wall,
  // startup runs in child processes, so its CPU time is not ours to measure.
  cpuMedian: cpu ? median(cpu) : undefined,
  cpuBest: cpu ? best(cpu) : undefined,
  cpuSamples: cpu,
  unit: "ms",
});

const report = {
  label,
  bun: Bun.version,
  executable: process.execPath,
  rounds,
  startup,
  phases: [
    phaseReport("startup", startup, undefined),
    ...phases.map(({ name }) => phaseReport(name, samples.get(name), cpuSamples.get(name))),
    phaseReport("http", samples.get("http"), cpuSamples.get("http")),
  ],
  total: {
    median: median(roundTotals),
    best: best(roundTotals),
    samples: roundTotals,
    cpuMedian: median(roundCpuTotals),
    cpuSamples: roundCpuTotals,
    unit: "ms",
  },
};

rmSync(scratch, { recursive: true, force: true });

if (asJson) {
  console.log(JSON.stringify(report, null, 2));
} else {
  const width = Math.max(...report.phases.map(p => p.name.length), "phase".length);
  const col = (value) => (value === undefined ? "-" : fmt(value));
  console.log(`${report.label}  (bun ${report.bun}, ${rounds} rounds)`);
  console.log(
    `${"phase".padEnd(width)}  ${"wall med".padStart(9)} ${"wall min".padStart(9)}` +
      `  ${"cpu med".padStart(8)} ${"cpu min".padStart(8)}`,
  );
  for (const p of report.phases) {
    console.log(
      `${p.name.padEnd(width)}  ${fmt(p.median).padStart(9)} ${fmt(p.best).padStart(9)}` +
        `  ${col(p.cpuMedian).padStart(8)} ${col(p.cpuBest).padStart(8)}`,
    );
  }
  console.log(
    `${"total (ex startup)".padEnd(width)}  ${fmt(report.total.median).padStart(9)} ${fmt(report.total.best).padStart(9)}` +
      `  ${col(report.total.cpuMedian).padStart(8)} ${col(best(report.total.cpuSamples)).padStart(8)}`,
  );
}
