// A/B two bun binaries on this machine, interleaved so drift hits both equally.
//
// The target box is a 2-core Celeron with no thermal headroom, so "run A, then
// run B" is not a fair comparison: whichever runs second inherits a hotter CPU.
// This spawns the two binaries alternately, several rounds each, and reports the
// per-phase median with the delta.
//
// Usage:
//
//   taskset -c 0 bun ci/bench-ab.mjs --a=/path/to/bun-baseline \
//                                   --b=/path/to/bun-pgo --runs=3 --rounds=5
//
// Both binaries must be runnable here (this box has no SSE4.x/AVX), which is
// why the CI builds a baseline binary in the first place.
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
  console.error("usage: bun ci/bench-ab.mjs --a=<bun> --b=<bun> [--runs=3] [--rounds=5]");
  process.exit(2);
}

const runs = Number(flag("runs", 3));
const rounds = Number(flag("rounds", 5));
const bench = new URL("./bench.mjs", import.meta.url).pathname;
const quiet = Boolean(flag("quiet", false));

const minimum = xs => Math.min(...xs);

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

/** name -> every raw sample from every run, so the median is over all samples. */
function pool(reports) {
  const pooled = new Map();
  for (const report of reports) {
    for (const phase of report.phases) {
      if (!pooled.has(phase.name)) pooled.set(phase.name, []);
      pooled.get(phase.name).push(...phase.samples);
    }
  }
  return pooled;
}

const pooledA = pool(collected.a);
const pooledB = pool(collected.b);
const names = [...pooledA.keys()];
const fmt = ms => (ms < 10 ? ms.toFixed(2) : ms < 100 ? ms.toFixed(1) : ms.toFixed(0));
const width = Math.max(...names.map(n => n.length), "phase".length);

console.log(`A: ${a}`);
console.log(`B: ${b}`);
console.log(`${runs} runs x ${rounds} rounds each, interleaved, median over all samples`);
console.log("");
const pct = (from, to) => `${to - from > 0 ? "+" : ""}${(((to - from) / from) * 100).toFixed(1)}%`;
console.log(
  `${"phase".padEnd(width)}  ${"A med".padStart(7)} ${"B med".padStart(7)} ${"B/A med".padStart(9)}` +
    `  ${"A min".padStart(7)} ${"B min".padStart(7)} ${"B/A min".padStart(9)}`,
);
for (const name of names) {
  const aSamples = pooledA.get(name);
  const bSamples = pooledB.get(name);
  const [aMed, bMed] = [median(aSamples), median(bSamples)];
  const [aMin, bMin] = [minimum(aSamples), minimum(bSamples)];
  console.log(
    `${name.padEnd(width)}  ${fmt(aMed).padStart(7)} ${fmt(bMed).padStart(7)} ${pct(aMed, bMed).padStart(9)}` +
      `  ${fmt(aMin).padStart(7)} ${fmt(bMin).padStart(7)} ${pct(aMin, bMin).padStart(9)}`,
  );
}

const totalA = pooledA.get("total") ?? [];
const totalB = pooledB.get("total") ?? [];
if (totalA.length && totalB.length) {
  console.log("");
  console.log(
    `total (ex startup): median A ${fmt(median(totalA))} ms -> B ${fmt(median(totalB))} ms (${pct(median(totalA), median(totalB))});` +
      ` min A ${fmt(minimum(totalA))} ms -> B ${fmt(minimum(totalB))} ms (${pct(minimum(totalA), minimum(totalB))})`,
  );
}
console.log("");
console.log("Both columns are from the same interleaved runs. On a noisy desktop, compare the min column:");
console.log("the median moves with whatever else the machine is doing, the minimum does not.");
