// PGO training workload.
//
// Built with `--pgo-generate=/work/pgo`, the binary writes .profraw as it runs.
// Whatever this script exercises is what the second (profile-use) build will
// optimise for, so it should look like the real workload: start up, parse and
// emit JSON, push UTF-8 and regex through the string paths, hash, base64, run
// some JIT-heavy arithmetic, do the file IO a service does (medium file rewrite,
// Bun.write/Bun.file, scattered small reads, append-only log), and serve HTTP.
//
// Keep it short: the instrumented binary is several times slower than a release
// one, and CI pays for every second twice.

import { appendFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const t0 = performance.now();
const dir = mkdtempSync(join(tmpdir(), "pgo-"));
let sink = 0;

// 1. Object allocation + JSON: the shape of every API response magpie serves.
const big = {
  items: Array.from({ length: 400 }, (_, i) => ({
    id: i,
    name: `条目-${i}-测试🙂`,
    tags: ["alpha", "beta", "gamma"],
    nested: { n: i * 1.5, ok: i % 3 === 0, s: "x".repeat(i % 40) },
  })),
};
for (let i = 0; i < 60; i++) {
  const s = JSON.stringify(big);
  const back = JSON.parse(s);
  sink += back.items.length + s.length & 0xff;
}

// 2. UTF-8 encode/decode and regex: string hot paths in JSC/WTF.
const text = "中文压力测试 ".repeat(2000) + "🙂🙃".repeat(500);
for (let i = 0; i < 40; i++) {
  const bytes = new TextEncoder().encode(text);
  const decoded = new TextDecoder().decode(bytes);
  sink += decoded.length + bytes.length & 0xff;
  sink += (decoded.match(/[\u4e00-\u9fa5]+/gu) || []).length;
}

// 3. Hashing + base64: BoringSSL / SIMD paths.
const payload = Buffer.from(text);
for (let i = 0; i < 60; i++) {
  sink += new Bun.CryptoHasher("sha256").update(payload).digest("hex").length;
  sink += Buffer.from(payload).toString("base64").length;
  sink += Number(Bun.hash(payload) & 1n);
}

// 4. JIT-heavy numeric loops: the interpreter and baseline/optimising tiers.
function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2); }
const arr = new Float64Array(20000);
for (let i = 0; i < arr.length; i++) arr[i] = (i * 2654435761) % 9973;
for (let round = 0; round < 5; round++) {
  arr.sort();
  let acc = 0;
  for (let i = 0; i < arr.length; i++) acc += Math.sqrt(arr[i] + 1) / (i + 1);
  sink += acc & 0xff;
  sink += fib(18);
}

// 5. File IO. This section used to be 20 write/read pairs of one 46 KB file,
// which was too thin: the first PGO build then made the fileio phase 26%
// SLOWER than a non-PGO build of the same commit (ci/bench.mjs, 128 samples,
// twice), because the profile moved layout/inlining budget to the hot JSON and
// HTTP paths and left the fs paths cold. So train the shapes a gateway actually
// does, with the same APIs the benchmark uses, plus the neighbours they call:
//   - one medium file rewritten and read back as utf8 (exactly bench's fileio)
//   - Bun.write / Bun.file (the async path, different code than node:fs)
//   - many small files, read back in a shuffled order (directory + dentry work)
//   - append-mode log lines (what every service does on every request)
//   - stat/exists probes
// Sizes stay small on purpose: a couple of MB total, tens of ms of real IO. The
// goal is to make these code paths hot for the profile, not to dominate it.
const file = join(dir, "out.json");
const docText = JSON.stringify(big);
for (let i = 0; i < 40; i++) {
  writeFileSync(file, docText);
  sink += readFileSync(file, "utf8").length & 0xff;
  if (i % 8 === 0) await Bun.write(file, docText); // Bun.write flushes through a different path
  sink += (await Bun.file(file).text()).length & 0xff;
  if (i % 8 === 0) sink += (await Bun.file(file).arrayBuffer()).byteLength & 0xff;
}

const many = mkdtempSync(join(tmpdir(), "pgo-io-"));
const chunk = "x".repeat(4000);
const names = [];
for (let i = 0; i < 240; i++) {
  const name = join(many, `part-${i}.json`);
  names.push(name);
  writeFileSync(name, chunk + i);
}
for (let i = 0; i < 240; i++) {
  const name = names[(i * 7919) % 240]; // stride coprime with 240: a scattered walk
  sink += readFileSync(name, "utf8").length & 0xff;
  if (i % 16 === 0) sink += (await Bun.file(name).exists()) ? 1 : 0;
}

const logFile = join(many, "access.log");
for (let i = 0; i < 240; i++) appendFileSync(logFile, `GET /probe/${i} 200 ${i * 2654435761 % 9973}\n`);
sink += readFileSync(logFile, "utf8").length & 0xff;
rmSync(many, { recursive: true, force: true });
rmSync(dir, { recursive: true, force: true });

// 6. One HTTP round trip: bun's server + fetch stack.
const server = Bun.serve({
  port: 0,
  fetch(req) { return new Response(`ok ${new URL(req.url).pathname}`); },
});
for (let i = 0; i < 20; i++) {
  const r = await fetch(`http://127.0.0.1:${server.port}/probe/${i}`);
  sink += (await r.text()).length;
}
server.stop(true);

const ms = (performance.now() - t0).toFixed(0);
console.log(`PGO training done in ${ms} ms (sink=${sink})`);
if (sink < 0) console.log("unreachable");
