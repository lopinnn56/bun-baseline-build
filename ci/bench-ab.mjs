// A/B two bun binaries on this machine, interleaved so drift hits both equally.
//
// The target box is a 2-core Celeron with no thermal headroom, so "run A, then
// run B" is not a fair comparison: whichever runs second inherits a hotter CPU
// (and whatever the desktop is doing). This spawns the two binaries
// alternately, several rounds each, and reports the per-phase delta.
//
// Read the CPU column. It is process CPU time (user+sys) for the phase, so the
// browser and the editor stealing wall-clock time do not move it; on this
// machine the same binary compared against itself shows +-13% in wall clock and
// only a few percent in CPU time.
//
// Usage:
//
//   taskset -c 0 bun ci/bench-ab.mjs --a=/path/to/bun-baseline \
//                                   --b=/path/to/bun-pgo --runs=5 --rounds=12
//
// Both binaries must be runnable here (this box has no SSE4.x/AVX), which is
// why CI builds a baseline binary in the first place.
//
// Exit code is 0 even when B is slower: the point is the table, not a verdict.

const argv = Bun.argv.slice(2);
const flag = (name, fallback) => {
  const hit = argv.find(a => a === `--${name}` || a.startsWith(`--${name}=`));
  if (!hit) return fallback;
  return hit.includes("=") ? hit.slice(hit.indexOf("=") + 1) : true;
};

const a = flag("a");
const b = flag("b");
if (!a || !b) {
  console.error("usage: bun ci/bench-ab.mjs --a=<bun> --b=<bun> [--runs=5] [--rounds=12]");
  process.exit(2);
}

const runs = Number(flag("runs", 5));
const rounds = Number(flag("rounds", 12));
const bench = new URL("./bench.mjs", import.meta.url).pathname;
const quiet = Boolean(flag("quiet", false));

const median = xs => {
  const sorted = [...xs].sort((x, y) => x - y);
  const mid = sorted.length >> 1;
  return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
};

/** Run the bench once inside `exe` and return its JSON report. */
function measure(exe, label) {
  const result = Bun.spawnSync([exe, bench, `--rounds=${rounds}`, "--json", `--label=${label}`], {
    stdout: "pipe",
    stderr: "pipe",
    env: { ...process.env },
  });
  if (result.exitCode !== 0) {
    console.error(`bench failed inside ${exe} (exit ${result.exitCode})`);
    console.error(result.stderr.toString().slice(-2000));
    process.exit(1);
  }
  return JSON.parse(result.stdout.toString());
}

const collected = { a: [], b: [] };
// Interleave: A then B each run, so both see the same machine conditions.
for (let run = 1; run <= runs; run++) {
  if (!quiet) console.error(`run ${run}/${runs}: A`);
  collected.a.push(measure(a, "A"));
  if (!quiet) console.error(`run ${run}/${runs}: B`);
  collected.b.push(measure(b, "B"));
}

/** phase name -> every raw sample from every run. */
function pool(reports, pick) {
  const pooled = new Map();
  for (const report of reports) {
    for (const phase of report.phases) {
      const samples = pick(phase);
      if (!samples) continue;
      if (!pooled.has(phase.name)) pooled.set(phase.name, []);
      pooled.get(phase.name).push(...samples);
    }
  }
  return pooled;
}

const cpuA = pool(collected.a, p => p.cpuSamples);
const cpuB = pool(collected.b, p => p.cpuSamples);
const wallA = pool(collected.a, p => p.samples);
const wallB = pool(collected.b, p => p.samples);
const names = [...wallA.keys()];

const fmt = ms => (ms < 10 ? ms.toFixed(2) : ms < 100 ? ms.toFixed(1) : ms.toFixed(0));
const pct = (from, to) => `${to - from > 0 ? "+" : ""}${(((to - from) / from) * 100).toFixed(1)}%`;
const width = Math.max(...names.map(n => n.length), "phase".length);

console.log(`A: ${a}`);
console.log(`B: ${b}`);
console.log(`${runs} runs x ${rounds} rounds each, interleaved, medians over all samples`);
console.log("");
console.log(
  `${"phase".padEnd(width)}  ${"A cpu".padStart(7)} ${"B cpu".padStart(7)} ${"B/A".padStart(8)}` +
    `  ${"A wall".padStart(7)} ${"B wall".padStart(7)} ${"B/A".padStart(8)}`,
);
for (const name of names) {
  const [aCpu, bCpu] = [cpuA.get(name), cpuB.get(name)];
  const [aWall, bWall] = [wallA.get(name), wallB.get(name)];
  const cpuCells = aCpu && bCpu
    ? `${fmt(median(aCpu)).padStart(7)} ${fmt(median(bCpu)).padStart(7)} ${pct(median(aCpu), median(bCpu)).padStart(8)}`
    : `${"-".padStart(7)} ${"-".padStart(7)} ${"n/a".padStart(8)}`;
  console.log(
    `${name.padEnd(width)}  ${cpuCells}` +
      `  ${fmt(median(aWall)).padStart(7)} ${fmt(median(bWall)).padStart(7)} ${pct(median(aWall), median(bWall)).padStart(8)}`,
  );
}

const totalA = collected.a.at(-1).total;
const totalB = collected.b.at(-1).total;
const allCpuA = collected.a.flatMap(r => r.total.cpuSamples ?? []);
const allCpuB = collected.b.flatMap(r => r.total.cpuSamples ?? []);
console.log("");
console.log(
  `total (ex startup): cpu A ${fmt(median(allCpuA))} ms -> B ${fmt(median(allCpuB))} ms (${pct(median(allCpuA), median(allCpuB))});` +
    ` wall A ${fmt(median(collected.a.flatMap(r => r.total.samples)))} ms -> B ${fmt(median(collected.b.flatMap(r => r.total.samples)))} ms` +
    ` (${pct(median(collected.a.flatMap(r => r.total.samples)), median(collected.b.flatMap(r => r.total.samples)))})`,
);
console.log("");
console.log(`Reference: this machine shows +-13% wall / a few % cpu when the same binary is A/B'd against itself,`);
console.log(`so treat a cpu delta under ~5% as noise. (${totalA.rounds ?? rounds} rounds per report)`);
