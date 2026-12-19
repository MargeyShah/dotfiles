// Headless redemption of an `ocjoin_` machine-join string — the pairing
// dance the OpenCode desktop app performs, minus the UI. Implements
// Link.dial from packages/core/src/machine/link.ts (anomalyco/opencode):
// Noise_XX_25519_AESGCM_SHA256 over the home's link WebSocket.
//
//   node pair.mjs <ocjoin-string | @file | -> <seed-file> [ws-url]
//
// <seed-file> is the worker identity's 32-byte Ed25519 seed (raw bytes, or
// base64/base64url text thereof) — the same seed the container worker's
// KEY_FILE points at. The join string carries the home's Ed25519 public
// key, the 32-byte join secret, an expiry, and the reach URLs (join.ts:
// ocjoin_ + base64url(JSON{v, home, secret, expires, reach[]}), keys
// base64url, 32 bytes each).
//
// Prints "WELCOME <machine-name>" — the name the home paired this key
// with. After that the identity is paired: later dials (machine-worker.mjs)
// prove the key only, no secret (flag=0 + 32 zero bytes). ONE worker per
// key: a second instance with the same seed flaps the machine.
//
// The join string is single-use and short-TTL: pass it via stdin (`-`) so
// it never lands in argv/shell history.
//
// The crypto helpers and Noise class below are hand-copied from
// machine-worker.mjs (kept in sync deliberately: machine-worker.mjs runs
// its loop on load, so it cannot be imported).
import crypto from "node:crypto";
import { readFileSync } from "node:fs";

const PROTOCOL = "Noise_XX_25519_AESGCM_SHA256";
const PROLOGUE = Buffer.from("opencode-link-v1");
const HOME = Buffer.from("opencode-link-v1/home:");
const MACHINE = Buffer.from("opencode-link-v1/machine:");
const XPRIV = Buffer.from("302e020100300506032b656e04220420", "hex");
const XPUB = Buffer.from("302a300506032b656e032100", "hex");
const EPRIV = Buffer.from("302e020100300506032b657004220420", "hex");
const EPUB = Buffer.from("302a300506032b6570032100", "hex");
const EMPTY = Buffer.from([]);
const KEY_LEN = 32;
const cat = (...xs) => Buffer.concat(xs.map((x) => Buffer.from(x)));
const sha256 = (d) => crypto.createHash("sha256").update(d).digest();
const hmac = (k, d) => crypto.createHmac("sha256", k).update(d).digest();
const hkdf = (ck, ikm) => { const t = hmac(ck, ikm); const o1 = hmac(t, Buffer.from([1])); return [o1, hmac(t, cat(o1, Buffer.from([2])))]; };
const xPriv = (s) => crypto.createPrivateKey({ key: cat(XPRIV, s), format: "der", type: "pkcs8" });
const xPub = (p) => new Uint8Array(crypto.createPublicKey(p).export({ format: "der", type: "spki" }).subarray(XPUB.length));
const xDH = (p, peer) => new Uint8Array(crypto.diffieHellman({ privateKey: p, publicKey: crypto.createPublicKey({ key: cat(XPUB, peer), format: "der", type: "spki" }) }));
const edPriv = (s) => crypto.createPrivateKey({ key: cat(EPRIV, s), format: "der", type: "pkcs8" });
const edPub = (p) => new Uint8Array(crypto.createPublicKey(p).export({ format: "der", type: "spki" }).subarray(EPUB.length));
const edSign = (p, d) => new Uint8Array(crypto.sign(null, d, p));
const edVerify = (pub, d, sig) => { try { return crypto.verify(null, d, crypto.createPublicKey({ key: cat(EPUB, pub), format: "der", type: "spki" }), sig); } catch { return false; } };

class Noise {
  constructor(s, e) { this.h = Buffer.alloc(32); Buffer.from(PROTOCOL).copy(this.h); this.ck = this.h.slice(); this.k = undefined; this.n = 0n; this.s = s; this.e = e; this.step = 0; this.pattern = [["e"], ["e", "ee", "s", "es"], ["s", "se"]]; this.mixHash(PROLOGUE); }
  mixHash(d) { this.h = sha256(cat(this.h, d)); }
  mixKey(ikm) { const [ck, k] = hkdf(this.ck, ikm); this.ck = ck; this.k = k; this.n = 0n; }
  nonce() { const b = Buffer.alloc(12); b.writeBigUInt64BE(this.n, 4); return b; }
  enc(pt) { if (!this.k) return Buffer.from(pt); const c = crypto.createCipheriv("aes-256-gcm", this.k, this.nonce(), { authTagLength: 16 }); c.setAAD(this.h); return cat(c.update(pt), c.final(), c.getAuthTag()); }
  dec(ct) { if (!this.k) return Buffer.from(ct); const c = crypto.createDecipheriv("aes-256-gcm", this.k, this.nonce(), { authTagLength: 16 }); c.setAAD(this.h); c.setAuthTag(ct.subarray(ct.length - 16)); return cat(c.update(ct.subarray(0, ct.length - 16)), c.final()); }
  encHash(pt) { const c = this.enc(pt); this.mixHash(c); this.n++; return c; }
  decHash(ct) { const p = this.dec(ct); this.mixHash(ct); this.n++; return p; }
  dh(tok) { const local = tok[0] === "e" ? this.e : this.s; const remote = tok[1] === "e" ? this.re : this.rs; this.mixKey(xDH(local.priv, remote)); }
  write(payload) { const parts = []; for (const tok of this.pattern[this.step]) { if (tok === "e") { parts.push(this.e.pub); this.mixHash(this.e.pub); } else if (tok === "s") parts.push(this.encHash(this.s.pub)); else this.dh(tok); } parts.push(this.encHash(payload)); this.step++; return cat(...parts); }
  read(msg) { let off = 0; for (const tok of this.pattern[this.step]) { if (tok === "e") { this.re = msg.subarray(off, off + 32); off += 32; this.mixHash(this.re); } else if (tok === "s") { const len = 32 + (this.k ? 16 : 0); this.rs = this.decHash(msg.subarray(off, off + len)); off += len; } else this.dh(tok); } const p = this.decHash(msg.subarray(off)); this.step++; return p; }
}
const cipherState = (key) => { let k = key, n = 0n; const nonce = () => { const b = Buffer.alloc(12); b.writeBigUInt64BE(n++, 4); return b; }; return {
  enc: (pt) => { const c = crypto.createCipheriv("aes-256-gcm", k, nonce(), { authTagLength: 16 }); return cat(c.update(pt), c.final(), c.getAuthTag()); },
  dec: (ct) => { const c = crypto.createDecipheriv("aes-256-gcm", k, nonce(), { authTagLength: 16 }); c.setAuthTag(ct.subarray(ct.length - 16)); return cat(c.update(ct.subarray(0, ct.length - 16)), c.final()); },
}; };

// --- join string (join.ts) -------------------------------------------------
const PREFIX = "ocjoin_";
const parseJoin = (text) => {
  if (text.length > 4096 || !text.startsWith(PREFIX)) throw new Error("not an ocjoin_ string");
  const encoded = text.slice(PREFIX.length);
  const bytes = Buffer.from(encoded, "base64url");
  // Only canonical text passes (mirrors join.ts decode).
  if (bytes.toString("base64url") !== encoded) throw new Error("join is not canonical base64url");
  const wire = JSON.parse(bytes.toString("utf8"));
  if (wire.v !== 1) throw new Error("unsupported join version: " + wire.v);
  if (!(wire.expires > Date.now())) throw new Error("join expired at " + new Date(wire.expires).toISOString());
  const home = Buffer.from(wire.home, "base64url");
  const secret = Buffer.from(wire.secret, "base64url");
  if (home.length !== KEY_LEN) throw new Error("join home key is not 32 bytes");
  if (secret.length !== KEY_LEN) throw new Error("join secret is not 32 bytes");
  return { home, secret, reach: Array.isArray(wire.reach) ? wire.reach : [] };
};

const readSeed = (p) => {
  const raw = readFileSync(p);
  if (raw.length === KEY_LEN) return raw;
  const text = raw.toString("utf8").trim();
  for (const enc of ["base64url", "base64"]) {
    const d = Buffer.from(text, enc);
    if (d.length === KEY_LEN) return d;
  }
  throw new Error(p + ": not a 32-byte seed (raw or base64)");
};

// reach entry {type:"url", url} -> dial URL. The CLI already expands --url
// to the full ws link; accept ws(s) as-is and convert http(s) + link path.
const wsUrl = (reach, fallback) => {
  for (const r of reach) {
    if (r && r.type === "url" && typeof r.url === "string") {
      try {
        const u = new URL(r.url);
        if (u.protocol === "ws:" || u.protocol === "wss:") return u.toString();
        if (u.protocol === "http:" || u.protocol === "https:") {
          return (u.protocol === "https:" ? "wss:" : "ws:") + "//" + u.host + "/api/experimental/machine/link";
        }
      } catch { /* skip malformed */ }
    }
  }
  return fallback;
};

// --- dial (Link.dial, worker side) ------------------------------------------
const args = process.argv.slice(2);
const [joinArg, seedPath] = args;
if (!joinArg || !seedPath) {
  console.error("usage: node pair.mjs <ocjoin-string|@file|-> <seed-file> [ws-url]");
  process.exit(2);
}
let joinText = joinArg;
if (joinArg === "-") joinText = readFileSync(0, "utf8").trim();
else if (joinArg.startsWith("@")) joinText = readFileSync(joinArg.slice(1), "utf8").trim();

const join = parseJoin(joinText);
const seed = readSeed(seedPath);
const idPriv = edPriv(seed), idPub = edPub(idPriv);
const url = wsUrl(join.reach, args[2] || process.env.HOME_URL);
if (!url) { console.error("pair failed: no ws url (join reach unusable; pass [ws-url] or set HOME_URL)"); process.exit(1); }
console.error("pair: dialing " + url + " as identity " + Buffer.from(idPub).toString("base64url"));

const ws = new WebSocket(url);
ws.binaryType = "arraybuffer";
const q = [], w = []; let closed = false;
ws.addEventListener("message", (e) => { const d = Buffer.from(new Uint8Array(e.data)); w.length ? w.shift()(d) : q.push(d); });
ws.addEventListener("close", () => { closed = true; while (w.length) w.shift()(undefined); });
const recv = () => new Promise((res, rej) => { if (closed) return rej(new Error("closed")); q.length ? res(q.shift()) : w.push(res); });
const recvTimeout = (ms) => new Promise((res, rej) => { const t = setTimeout(() => rej(new Error("recv timeout")), ms); const done = (d) => { clearTimeout(t); res(d); }; q.length ? done(q.shift()) : w.push(done); });
const sendRaw = (b) => ws.send(new Uint8Array(b));
await new Promise((res, rej) => { ws.addEventListener("open", res); ws.addEventListener("error", () => rej(new Error("ws error"))); ws.addEventListener("close", (e) => rej(new Error("ws closed " + e.code))); });

const sKp = { priv: xPriv(crypto.randomBytes(32)) }; sKp.pub = xPub(sKp.priv);
const eKp = { priv: xPriv(crypto.randomBytes(32)) }; eKp.pub = xPub(eKp.priv);
const noise = new Noise(sKp, eKp);

// msg1: e
sendRaw(noise.write(EMPTY));
const h1 = noise.h.slice();
// msg2: e,s,{home || sig(home, HOME || homeStatic || h1)} — 192 bytes
const m2 = await recvTimeout(15000);
if (m2.length !== 192) throw new Error("bad msg2 length " + m2.length);
const payload = noise.read(m2);
if (!Buffer.from(payload.subarray(0, 32)).equals(join.home)) throw new Error("home key mismatch");
if (!edVerify(join.home, cat(HOME, noise.rs, h1), payload.subarray(32, 96))) throw new Error("home sig invalid");
const h2 = noise.h.slice();
// msg3: s,{workerKey || sig(worker, MACHINE || workerStatic || h2) || flag(1) || secret}
sendRaw(noise.write(cat(idPub, edSign(idPriv, cat(MACHINE, sKp.pub, h2)), Buffer.from([1]), join.secret)));

const [i2r, r2i] = hkdf(noise.ck, EMPTY);
const receive = cipherState(r2i);
// The home's first transport message is not a frame: the welcome (machine name).
const welcome = await recvTimeout(10000);
const name = receive.dec(welcome).toString("utf8");
console.log("WELCOME " + name);
ws.close();