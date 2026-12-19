// PGO training workload.
//
// Built with `--pgo-generate=/work/pgo`, the binary writes .profraw as it runs.
// Whatever this script exercises is what the second (profile-use) build will
// optimise for, so it should look like the real workload: start up, parse and
// emit JSON, push UTF-8 and regex through the string paths, hash, base64, run
// some JIT-heavy arithmetic, do file IO, and serve one HTTP request.
//
// Keep it short: the instrumented binary is several times slower than a release
// one, and CI pays for every second twice.

import { writeFileSync, readFileSync, mkdtempSync } from "node:fs";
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

// 5. File IO + module-ish work.
const file = join(dir, "out.json");
for (let i = 0; i < 20; i++) {
  writeFileSync(file, JSON.stringify(big));
  sink += readFileSync(file, "utf8").length & 0xff;
}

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
