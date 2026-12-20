#!/usr/bin/env bash
# audit-isa.sh -- fail a bun build that would #UD on the target CPU.
# Target: Intel Wolfdale / Celeron E3200 -> SSE2 + SSSE3 only.
#         No SSE4.1/4.2, no AVX/AVX2/AVX-512, no BMI/FMA/AES/PCLMUL/SHA/MOVBE/RDRAND.
#
#   audit-isa.sh <bun-binary> [--dynamic] [--native] [--allow 0xSTART-0xEND]...
#                             [--range 0xSTART-0xEND] [--max-hits N]
#
# Static : linear-sweeps EVERY executable section (the whole .text, not a window),
#          classifies each instruction, prints exact hit addresses + raw disassembly.
#          Exit 1 if a fatal instruction is found outside an --allow range.
# Dynamic: runs a JS/CLI corpus under `qemu-x86_64 -cpu core2duo` (or on the host with
#          --native) and fails on SIGILL. The qemu model is a real detector: a one-line
#          `popcnt` probe dies under it, so an unguarded SSE4.2 path cannot pass silently.
#
# Needs: readelf, objdump, gawk-or-mawk (portable awk), timeout, sha256sum.
# The binary is stripped, so hits cannot be named from it; keep the symtab (or ship a
# .gnu_debuglink) when you want function names in the report.
# For CI: pipe stdout into $GITHUB_STEP_SUMMARY-friendly text; exit status is the gate.
#
# In this repo: the old workflow step sampled an 8 MiB window of .text and only
# printed counts (informational). This one covers every executable section
# (~30.8 M instructions on a 141 MB bun) and fails. ci/audit-baseline.sh wraps it
# for CI: "the only non-baseline code is the runtime-dispatched Highway SIMD
# blocks" becomes a pass/fail gate.

set -uo pipefail

BIN=""; DYNAMIC=0; NATIVE=0; RANGE=""; MAXHITS=40; ALLOW=()
while [ $# -gt 0 ]; do
  case $1 in
    --dynamic) DYNAMIC=1 ;;
    --native)  NATIVE=1; DYNAMIC=1 ;;
    --allow)   ALLOW+=("$2"); shift ;;
    --range)   RANGE=$2; shift ;;
    --max-hits) MAXHITS=$2; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    -*) echo "audit-isa: unknown option $1" >&2; exit 2 ;;
    *) BIN=$1 ;;
  esac; shift
done
[ -n "$BIN" ] && [ -f "$BIN" ] || { sed -n '2,12p' "$0" >&2; exit 2; }

TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT

echo "== artifact =="
file "$BIN" | cut -c1-150
sha256sum "$BIN" | awk '{print "sha256 " $1}'
if [ -n "${EXPECT_SHA256:-}" ]; then
  got=$(sha256sum "$BIN" | cut -d' ' -f1)
  [ "$got" = "$EXPECT_SHA256" ] || { echo "FATAL: sha256 mismatch"; exit 1; }
fi

# ---- static scan ------------------------------------------------------------
cat > "$TMP/scan.awk" <<'AWK'
function h2d(s,   i,c,v) { s=tolower(s); sub(/^0x/,"",s); v=0; for (i=1;i<=length(s);i++) { c=index("0123456789abcdef",substr(s,i,1))-1; if (c<0) return -1; v=v*16+c } return v }
BEGIN {
  FS="\t"; WARN=ENVIRON["WARN"]
  split("popcnt crc32 crc32b crc32w crc32l crc32q pcmpestri pcmpestrm pcmpistri pcmpistrm pcmpgtq ptest " \
        "blendps blendpd blendvps blendvpd pblendvb pblendw dpps dppd extractps insertps movntdqa mpsadbw " \
        "packusdw pcmpeqq pextrb pextrd pextrq phminposuw pinsrb pinsrd pinsrq pmaxsb pmaxsd pmaxud pmaxuw " \
        "pminsb pminsd pminud pminuw pmovsxbw pmovsxbd pmovsxbq pmovsxwd pmovsxwq pmovsxdq pmovzxbw pmovzxbd " \
        "pmovzxbq pmovzxwd pmovzxwq pmovzxdq pmuldq pmulld roundps roundpd roundss roundsd " \
        "aesenc aesenclast aesdec aesdeclast aesimc aeskeygenassist pclmulqdq " \
        "sha1rnds4 sha1nexte sha1msg1 sha1msg2 sha256rnds2 sha256msg1 sha256msg2 " \
        "movbe rdrand rdseed andn bextr blsi blsmsk blsr bzhi mulx pdep pext rorx sarx shlx shrx adcx adox " \
        "kmovb kmovw kmovd kmovq kandb kandw kandd kandq korb korw kord korq kortestb kortestw kortestd " \
        "kortestq ktestb ktestw ktestd ktestq kxorb kxorw kxord kxorq knotb knotw knotd knotq", F, " ")
  split("lzcnt tzcnt rdtscp xsave xsaveopt xsavec xsaves xrstor xrstors xgetbv prefetchw prefetchwt1 clflushopt clwb clzero", W, " ")
  split("verr verw vmcall vmclear vmfunc vmlaunch vmload vmmcall vmptrld vmptrst vmread vmresume vmrun vmsave vmwrite vmxoff vmxon", O, " ")
  for (i in F) fatal[F[i]]=1; for (i in W) warn[W[i]]=1; for (i in O) nonvec[O[i]]=1
  lo = (ENVIRON["LO"]=="") ? -1 : h2d(ENVIRON["LO"]); hi = (ENVIRON["HI"]=="") ? -1 : h2d(ENVIRON["HI"])
  n=0; nf=0; nw=0
}
NF>=3 && $1 ~ /^[ \t]*[0-9a-f]+:$/ {
  a=$1; gsub(/[ \t:]/,"",a); d=h2d(a)
  if (lo>=0 && (d<lo || d>=hi)) next
  b0=tolower(substr($2,1,2)); nt=split($3,t,/[ \t]+/); k=1
  while (k<=nt && t[k] ~ /^(rep|repe|repz|repne|repnz|lock|bnd|notrack|data16|addr32|xacquire|xrelease|cs|ds|es|fs|gs|ss)$/) k++
  m=tolower(t[k]); if (m=="") next; n++
  c=""
  if (b0=="c4"||b0=="c5") c="VEX(AVX/AVX2/BMI/FMA)"
  else if (b0=="62") c="EVEX(AVX-512)"
  else if (m in fatal) c="SSE4.1+/" m
  else if (m in nonvec) c=""
  else if (m ~ /^v[a-z]/) c="AVX/" m
  else if (m in warn) { nw++; if (nw<=300) print a "\t" m "\t" $3 > WARN; next }
  else next
  nf++; print a "\t" c "\t" $3
}
END { printf "#instructions\t%d\n#fatal_hits\t%d\n#warn_hits\t%d\n", n, nf, nw > "/dev/stderr" }
AWK

echo "== static scan =="
SECTIONS=$(readelf -SW "$BIN" | awk '$3=="PROGBITS" && $8 ~ /X/ {print $2, $4, $6}')
[ -n "$SECTIONS" ] || { echo "FATAL: no executable sections"; exit 2; }
TINSN=0; TFAT=0; TWARN=0
: > "$TMP/all.hits"; : > "$TMP/all.warn"
while read -r name va sz; do
  [ -n "${name:-}" ] || continue
  [ "$va" = "0000000000000000" ] && continue
  LO=""; HI=""
  if [ -n "$RANGE" ]; then LO=${RANGE%-*}; HI=${RANGE#*-}; fi
  RNG=(); [ -n "$LO" ] && RNG=(--start-address="$LO" --stop-address="$HI")
  objdump -d -M intel -j "$name" "${RNG[@]}" "$BIN" 2>/dev/null \
    | LO=$LO HI=$HI WARN="$TMP/warn.$name" awk -f "$TMP/scan.awk" > "$TMP/hits.$name" 2> "$TMP/stat.$name"
  s=$(cat "$TMP/stat.$name" 2>/dev/null | head -1)
  printf '  %-10s %-18s %s hits  %s\n' "$name" "$va" "$(grep -c . "$TMP/hits.$name")" "$s"
  cat "$TMP/hits.$name" >> "$TMP/all.hits"
  [ -f "$TMP/warn.$name" ] && cat "$TMP/warn.$name" >> "$TMP/all.warn"
done <<< "$SECTIONS"
FATAL=$(wc -l < "$TMP/all.hits"); WARN=$(wc -l < "$TMP/all.warn")
echo "fatal=$FATAL warn=$WARN"

if [ "$FATAL" -gt 0 ]; then
  echo
  echo "== fatal clusters (merged at 64 KiB gaps) =="
  awk -F'\t' -v maxc="$MAXHITS" '
    function h2d(s,  i,c,v){s=tolower(s);sub(/^0x/,"",s);v=0;for(i=1;i<=length(s);i++){c=index("0123456789abcdef",substr(s,i,1))-1;v=v*16+c}return v}
    function d2h(v){return sprintf("0x%x",v)}
    { d=h2d($1); if (NR==1) { start=d; last=d; cnt=1; next }
      if (d-last > 65536) { printf "  %s..%s  %d hits\n", d2h(start), d2h(last+1), cnt; start=d; cnt=0 }
      last=d; cnt++ }
    END { if (cnt) printf "  %s..%s  %d hits\n", d2h(start), d2h(last+1), cnt }' "$TMP/all.hits"
  echo "== classes =="
  awk -F'\t' '{print $2}' "$TMP/all.hits" | sort | uniq -c | sort -rn | head -15
  echo "== first hits =="
  head -"$MAXHITS" "$TMP/all.hits" | sed 's/^/  /'
fi
if [ "$WARN" -gt 0 ]; then
  echo "== warnings (legal on Wolfdale, or CPUID-dispatched -- check at runtime) =="
  awk -F'\t' '{print $2}' "$TMP/all.warn" | sort | uniq -c | sort -rn | head -8
fi

UNALLOWED=$FATAL
if [ "$FATAL" -gt 0 ] && [ "${#ALLOW[@]}" -gt 0 ]; then
  UNALLOWED=$(awk -F'\t' -v allow="${ALLOW[*]}" '
    function h2d(s,  i,c,v){s=tolower(s);sub(/^0x/,"",s);v=0;for(i=1;i<=length(s);i++){c=index("0123456789abcdef",substr(s,i,1))-1;v=v*16+c}return v}
    BEGIN { n=split(allow,A," "); for(i=1;i<=n;i++){split(A[i],B,"-"); lo[i]=h2d(B[1]); hi[i]=h2d(B[2])} }
    { d=h2d($1); ok=0; for(i in lo) if (d>=lo[i] && d<hi[i]) { ok=1; break } if (!ok) c++ }
    END { print c+0 }' "$TMP/all.hits")
fi
echo "unallowed_fatal=$UNALLOWED"

# ---- dynamic gate -----------------------------------------------------------
if [ "$DYNAMIC" = 1 ]; then
  echo "== dynamic gate =="
  if [ "$NATIVE" = 1 ]; then RUN=""; else
    command -v qemu-x86_64 >/dev/null || { echo "FATAL: qemu-x86_64 not found"; exit 2; }
    RUN="qemu-x86_64 -cpu core2duo"
  fi
  cat > "$TMP/corpus.js" <<'JS'
const N = Number(process.env.AUDIT_N || 1);
const step = (n, f) => { for (let i = 0; i < n; i++) f(i) };
const out = [];
let a = 0; step(2e6 * N, i => { a = (a + (i * 3) | 0) ^ (a >>> 1) });
const f = new Float64Array(2048); step(200 * N, r => { for (let i = 0; i < 2048; i++) f[i] = f[i] * 0.5 + Math.sqrt(i + r) });
out.push("jit", a, f[7].toFixed(2));
const big = "héllo wörld 😀 日本語 \u{10348} ".repeat(Math.max(200, 50000 * N));
const enc = new TextEncoder().encode(big), dec = new TextDecoder().decode(enc), buf = Buffer.from(big, "utf8");
out.push("utf8", enc.length, dec === big, buf.toString("utf8") === big);
out.push("width", Bun.stringWidth(big), Bun.stringWidth(big, { countAnsiEscapeCodes: true }));
for (const alg of ["sha256", "sha1", "md5", "sha512", "blake2b256"]) {
  const h = new Bun.CryptoHasher(alg); h.update(buf); out.push(alg, h.digest("hex").slice(0, 12));
}
out.push("hash", Bun.hash(big), Bun.hash.crc32(big), buf.toString("base64").length);
const items = []; step(20000 * N, i => items.push({ i, s: "héllo 😀 日本語", a: [1, 2.5, null] }));
const js = JSON.stringify(items); out.push("json", js.length, JSON.parse(js).length);
out.push("regex", (big.match(/[\u{1F600}-\u{1F64F}]+/gu) || []).length, /^\p{Script=Han}+$/u.test("日本語"), "ÄÖÜ".toLowerCase());
const z = Bun.zstdCompressSync(buf), gz = Bun.gzipSync(buf);
out.push("zstd", z.length, Buffer.from(Bun.zstdDecompressSync(z)).equals(buf), Buffer.from(Bun.gunzipSync(gz)).equals(buf));
out.push("bytes", buf.indexOf(Buffer.from("needle😀")), buf.includes("😀"), Buffer.concat([buf, buf]).length);
const srv = Bun.serve({ port: 0, fetch: r => new Response(JSON.stringify({ u: r.url, big: "é".repeat(2000) })) });
let ok = 0; for (let i = 0; i < 20; i++) { const j = await (await fetch(`http://127.0.0.1:${srv.port}/x?${i}`)).json(); if (j.big.length === 2000) ok++ }
srv.stop(true); out.push("serve", ok);
console.log(out.join(" "));
JS
  printf 'export const v = 1;\n' > "$TMP/lib.js"
  printf 'import { v } from "./lib";\nconsole.log("bundle", v, "héllo 😀");\n' > "$TMP/entry.js"
  fails=0
  run() {
    local name=$1 to=$2; shift 2
    local t0 rc tag
    t0=$(date +%s%N)
    timeout "$to" $RUN "$@" > "$TMP/$name.out" 2> "$TMP/$name.err"; rc=$?
    tag=PASS; case $rc in 0) ;; 124) tag=TIMEOUT ;; 132|4) tag=SIGILL ;; *) tag="FAIL($rc)" ;; esac
    printf '  %-8s %-10s %7dms  %s\n' "$tag" "$name" $(( ($(date +%s%N)-t0)/1000000 )) "$(head -c 110 "$TMP/$name.out")"
    [ "$tag" = PASS ] || { sed -n '1,3p' "$TMP/$name.err" | sed 's/^/     | /'; return 1; }
  }
  run version   60 "$BIN" --version || fails=$((fails+1))
  run revision  60 "$BIN" --revision || fails=$((fails+1))
  run corpus   600 "$BIN" run "$TMP/corpus.js" || fails=$((fails+1))
  run build    300 "$BIN" build "$TMP/entry.js" --outdir "$TMP/out" --target=bun --minify || fails=$((fails+1))
  run buildrun 120 "$BIN" run "$TMP/out/entry.js" || fails=$((fails+1))
  echo "dynamic_fails=$fails"
  [ "$fails" -eq 0 ] || exit 1
fi

echo
if [ "$UNALLOWED" -gt 0 ]; then
  echo "RESULT: FAIL -- $UNALLOWED instruction(s) that #UD on SSE2+SSSE3 outside allowed ranges"
  exit 1
fi
echo "RESULT: PASS -- no unallowed SSE4.1/4.2/AVX/BMI/AES/SHA instruction ($FATAL allowed dispatched hit(s), $WARN warning(s))"
exit 0
