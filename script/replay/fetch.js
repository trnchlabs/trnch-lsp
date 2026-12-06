// Fetches the last 7 days of Chainlink rounds of the stock feeds on Robinhood Chain mainnet.
// Usage: node script/replay/fetch.js   (writes test/data/replay-<SYMBOL>.json as [{t, answer}] ascending)
// No dependency: Node >= 18 (global fetch, honours the environment proxy through the runtime defaults).
const fs = require("fs");
const path = require("path");

const RPC = process.env.RPC_URL || "https://rpc.mainnet.chain.robinhood.com";
const FEEDS = {
  TSLA: "0x39eDf5ef54150A30d2C4F1b982FbB8f93050BC37",
  NVDA: "0x321A36e441DfBadA01Aa6f9884F14a344E133D1F",
  AAPL: "0x6B22A786bAa607d76728168703a39Ea9C99f2cD0",
};
const DAYS = 7;
const BATCH = 40;
const SEL_LATEST = "0xfeaf968c";
const SEL_ROUND = "0x9a6fc8f5";

async function rpc(calls) {
  const body = calls.map((c, i) => ({ jsonrpc: "2.0", id: i, method: "eth_call", params: [c, "latest"] }));
  for (let attempt = 0; ; attempt++) {
    try {
      const r = await fetch(RPC, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
      const j = await r.json();
      if (!Array.isArray(j)) throw new Error(JSON.stringify(j));
      return j.sort((a, b) => a.id - b.id);
    } catch (e) {
      if (attempt > 4) throw e;
      await new Promise((r) => setTimeout(r, 500 * (attempt + 1)));
    }
  }
}

function decode(res) {
  if (!res || !res.result || res.result.length < 2 + 5 * 64) return null;
  const h = res.result.slice(2);
  const w = (i) => BigInt("0x" + h.slice(i * 64, (i + 1) * 64));
  let ans = w(1);
  if (ans >= 1n << 255n) ans -= 1n << 256n;
  return { id: w(0), answer: ans, updatedAt: Number(w(3)) };
}

const idHex = (id) => id.toString(16).padStart(64, "0");

async function fetchFeed(sym, feed, cutoff) {
  const [lr] = await rpc([{ to: feed, data: SEL_LATEST }]);
  const latest = decode(lr);
  const phase = latest.id >> 64n;
  let n = latest.id & ((1n << 64n) - 1n);
  const rounds = [latest];
  let done = latest.updatedAt < cutoff;
  while (!done && n > 1n) {
    const ids = [];
    for (let k = 0n; k < BigInt(BATCH) && n - 1n - k >= 1n; k++) ids.push((phase << 64n) | (n - 1n - k));
    const res = await rpc(ids.map((id) => ({ to: feed, data: SEL_ROUND + idHex(id) })));
    for (const r of res) {
      const d = decode(r);
      if (!d) { done = true; break; }
      rounds.push(d);
      if (d.updatedAt < cutoff) { done = true; break; }
    }
    n -= BigInt(ids.length);
  }
  rounds.sort((a, b) => a.updatedAt - b.updatedAt || Number(a.id - b.id));
  return { phase, rounds };
}

(async () => {
  const now = Math.floor(Date.now() / 1000);
  const cutoff = now - DAYS * 86400;
  const out = path.join(__dirname, "..", "..", "test", "data");
  fs.mkdirSync(out, { recursive: true });
  for (const [sym, feed] of Object.entries(FEEDS)) {
    const { phase, rounds } = await fetchFeed(sym, feed, cutoff);
    const pts = rounds.map((r) => ({ t: r.updatedAt, answer: Number(r.answer) }));
    fs.writeFileSync(path.join(out, `replay-${sym}.json`), JSON.stringify(pts));
    console.log(sym, "phase", phase.toString(), "rounds", pts.length, "first", new Date(pts[0].t * 1000).toISOString(), "last", new Date(pts[pts.length - 1].t * 1000).toISOString(), "answer range", Math.min(...pts.map((p) => p.answer)), Math.max(...pts.map((p) => p.answer)));
  }
})();
