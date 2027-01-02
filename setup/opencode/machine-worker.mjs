// Headless opencode "machines" worker daemon (Link.connect + wire.ts).
// Dials the home, completes Noise_XX_25519_AESGCM_SHA256, sends Hello, and
// serves ToWorker frames: process run (output-file or streamed), stdin, attach,
// kill, release. Reconnects on drop AND on a stale half-open link (inbound
// silence beyond WORKER_STALE_MINUTES, default 15, with no jobs in flight —
// a dead TCP connection never fires ws close). Reads ~/.config/opencode/machines.json
// ({url, home}) and the peer key at ~/.local/state/opencode/machine/home-key.
//
//   bun machine-worker.mjs      (linux/mac)
//   node machine-worker.mjs     (Windows, node >= 22)
import crypto from "node:crypto";
import os from "node:os";
import { readFileSync, appendFileSync, writeFileSync, lstatSync, readdirSync, mkdirSync, rmSync, renameSync, existsSync, openSync, closeSync } from "node:fs";
import { spawn } from "node:child_process";
import path from "node:path";

const PROTOCOL = "Noise_XX_25519_AESGCM_SHA256";
const PROLOGUE = Buffer.from("opencode-link-v1");
const HOME = Buffer.from("opencode-link-v1/home:");
const MACHINE = Buffer.from("opencode-link-v1/machine:");
const XPRIV = Buffer.from("302e020100300506032b656e04220420", "hex");
const XPUB = Buffer.from("302a300506032b656e032100", "hex");
const EPRIV = Buffer.from("302e020100300506032b657004220420", "hex");
const EPUB = Buffer.from("302a300506032b6570032100", "hex");
const EMPTY = Buffer.from([]);
const NO_SECRET = Buffer.alloc(32);
const PIECE = 65535 - 16 - 1;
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
  constructor(s, e) { this.h = Buffer.alloc(32); Buffer.from(PROTOCOL).copy(this.h); this.ck = this.h.slice(); this.k = undefined; this.n = 0n; this.s = s; this.e = e; this.step = 0; this.pattern = [["e"], ["e","ee","s","es"], ["s","se"]]; this.mixHash(PROLOGUE); }
  mixHash(d) { this.h = sha256(cat(this.h, d)); }
  mixKey(ikm) { const [ck,k] = hkdf(this.ck, ikm); this.ck = ck; this.k = k; this.n = 0n; }
  nonce() { const b = Buffer.alloc(12); b.writeBigUInt64BE(this.n, 4); return b; }
  enc(pt) { if (!this.k) return Buffer.from(pt); const c = crypto.createCipheriv("aes-256-gcm", this.k, this.nonce(), { authTagLength: 16 }); c.setAAD(this.h); return cat(c.update(pt), c.final(), c.getAuthTag()); }
  dec(ct) { if (!this.k) return Buffer.from(ct); const d = crypto.createDecipheriv("aes-256-gcm", this.k, this.nonce(), { authTagLength: 16 }); d.setAAD(this.h); d.setAuthTag(ct.subarray(ct.length-16)); return cat(d.update(ct.subarray(0, ct.length-16)), d.final()); }
  encHash(pt) { const c = this.enc(pt); this.mixHash(c); this.n++; return c; }
  decHash(ct) { const p = this.dec(ct); this.mixHash(ct); this.n++; return p; }
  dh(tok) { const local = tok[0]==="e"?this.e:this.s; const remote = tok[1]==="e"?this.re:this.rs; this.mixKey(xDH(local.priv, remote)); }
  write(payload) { const parts=[]; for (const tok of this.pattern[this.step]) { if (tok==="e") { parts.push(this.e.pub); this.mixHash(this.e.pub); } else if (tok==="s") parts.push(this.encHash(this.s.pub)); else this.dh(tok); } parts.push(this.encHash(payload)); this.step++; return cat(...parts); }
  read(msg) { let off=0; for (const tok of this.pattern[this.step]) { if (tok==="e") { this.re = msg.subarray(off, off+32); off += 32; this.mixHash(this.re); } else if (tok==="s") { const len = 32 + (this.k?16:0); this.rs = this.decHash(msg.subarray(off, off+len)); off += len; } else this.dh(tok); } const p = this.decHash(msg.subarray(off)); this.step++; return p; }
}
const cipherState = (key) => { let k = key, n = 0n; const nonce = () => { const b = Buffer.alloc(12); b.writeBigUInt64BE(n++, 4); return b; }; return {
  enc: (pt) => { const c = crypto.createCipheriv("aes-256-gcm", k, nonce(), { authTagLength: 16 }); return cat(c.update(pt), c.final(), c.getAuthTag()); },
  dec: (ct) => { const d = crypto.createDecipheriv("aes-256-gcm", k, nonce(), { authTagLength: 16 }); d.setAuthTag(ct.subarray(ct.length-16)); return cat(d.update(ct.subarray(0, ct.length-16)), d.final()); },
}; };

const seed = readFileSync(process.env.KEY_FILE || `${os.homedir()}/.local/state/opencode/machine/home-key`);
const idPriv = edPriv(seed), idPub = edPub(idPriv);
const cfg = (() => { try { return JSON.parse(readFileSync(`${os.homedir()}/.config/opencode/machines.json`, "utf8")); } catch { return {}; } })();
const homeKey = Buffer.from(process.env.HOME_KEY || cfg.home, "base64url");
const url = process.env.HOME_URL || cfg.url;
const log = (...a) => console.error(new Date().toISOString(), ...a);
// Single instance per home: two workers on one peer key replace each
// other's link at the home and flap (`connected; hello sent` then
// `link ended: closed` ~0.01s later). Claim an exclusive pid lock before
// dialing; a duplicate exits 0 (launchd KeepAlive restarts it, where the
// lock then re-resolves — the holder keeps the link). A stale lock (dead
// holder) is stolen. WORKER_SINGLETON=0 disables; WORKER_SINGLETON_FILE
// overrides the path (containers have their own HOME/FS, so unaffected).
if (process.env.WORKER_SINGLETON !== "0") {
  const lockPath = process.env.WORKER_SINGLETON_FILE || `${os.homedir()}/.local/state/opencode/machine-worker.lock`;
  const acquire = () => {
    for (let attempt = 0; attempt < 3; attempt++) {
      try {
        mkdirSync(path.dirname(lockPath), { recursive: true });
        const fd = openSync(lockPath, "wx");
        try { writeFileSync(fd, String(process.pid)); } finally { closeSync(fd); }
        process.on("exit", () => { try { if (readFileSync(lockPath, "utf8").trim() === String(process.pid)) rmSync(lockPath, { force: true }); } catch {} });
        // Default SIGTERM/SIGINT termination skips `exit` handlers here.
        process.on("SIGTERM", () => process.exit(0));
        process.on("SIGINT", () => process.exit(0));
        return true;
      } catch (e) {
        if (e.code !== "EEXIST") return true; // lock unusable — don't block the only worker
        let holder = 0; try { holder = Number(readFileSync(lockPath, "utf8").trim()); } catch {}
        if (holder && holder !== process.pid) {
          try { process.kill(holder, 0); log("another worker (pid " + holder + ") holds the link — exiting"); process.exit(0); }
          catch (err) { if (err.code === "EPERM") { log("another worker (pid " + holder + ") holds the link — exiting"); process.exit(0); } }
        }
        try { rmSync(lockPath, { force: true }); } catch {}
      }
    }
    return true; // give up stealing — dial anyway rather than never connect
  };
  acquire();
}
// Backstop (opt-in, container workers): BACKSTOP_TOUCH=<path> — a file
// rewritten on every inbound message (job start/exit/stdin, fs ops, …);
// BACKSTOP_IDLE_MINUTES=<n> — exit 0 once that file is stale beyond n
// minutes (idle self-stop: the container's --rm cleans up, the host unit
// and its sleep guard release). Reaping is job-aware: a spawned job is
// never reaped mid-run even if it stays silent (long builds emit no
// inbound frames). Native workers set neither env var, so their
// behavior is unchanged. See docs/opencode-machines.md §cashew-ctr ›
// Files + §Next increments.
const ACTIVITY_FILE = process.env.BACKSTOP_TOUCH || "";
const JOB_LEASE_FILE = process.env.WORKER_JOB_LEASE_FILE || `${os.homedir()}/.local/state/opencode/worker-activity.jobs.${process.pid}`;
const IDLE_MIN = Number(process.env.BACKSTOP_IDLE_MINUTES || 0);
// Stale-link watchdog (native workers only): a half-open TCP connection
// (peer slept, network dropped without FIN/RST) NEVER fires ws "close", so
// the serve loop below blocks forever on readMsg() while KeepAlive keeps the
// process up — alive but unreachable (the 2026-12-21 incident: worker up
// since Saturday, route offline for days, no log to show why). With no
// spawned jobs, treat inbound silence beyond STALE_MS as dead: throw so the
// outer loop reconnects. Jobs in flight are never reaped (quiet builds emit
// no inbound frames; their exit frame is lost on a dead link — home-side
// timeouts cover that). Backstop (container) workers disable this (0):
// their idle self-stop already ends the process, and reconnect churn would
// fight it. The window re-arms per frame (it measures inbound silence); a
// healthy-but-silent idle link is recycled at the window edge — one cheap
// handshake per idle window, harmless because no jobs are in flight by
// definition.
const STALE_MS = IDLE_MIN > 0 ? 0 : Number(process.env.WORKER_STALE_MINUTES || 15) * 60000;
let lastActivity = Date.now();
let liveJobs = 0; // spawned children still running (their exit event = done)
const touchActivity = () => {
  if (!ACTIVITY_FILE) return;
  try { writeFileSync(ACTIVITY_FILE, new Date().toISOString()); } catch {}
};

const activeJobs = new Set();
const publishJobLease = () => {
  try {
    mkdirSync(path.dirname(JOB_LEASE_FILE), { recursive: true });
    const body = activeJobs.size ? `${Math.floor(Date.now() / 1000)} ${activeJobs.size}\n` : "";
    const tmp = `${JOB_LEASE_FILE}.${process.pid}.tmp`;
    writeFileSync(tmp, body, { mode: 0o600 });
    renameSync(tmp, JOB_LEASE_FILE);
  } catch (e) {
    log("job lease update failed:", String(e));
  }
};
const startJobLease = (id) => {
  activeJobs.add(id);
  liveJobs = activeJobs.size;
  touchActivity();
  publishJobLease();
};
const finishJobLease = (id) => {
  activeJobs.delete(id);
  liveJobs = activeJobs.size;
  touchActivity();
  publishJobLease();
};
const leaseHeartbeat = setInterval(() => {
  if (activeJobs.size > 0) publishJobLease();
}, 20_000);
leaseHeartbeat.unref();
process.on("exit", () => {
  clearInterval(leaseHeartbeat);
  try { rmSync(JOB_LEASE_FILE, { force: true }); } catch {}
});
publishJobLease(); // Clear a stale lease from a previous worker process.
const enc = (d) => Buffer.from(d).toString("base64");
const ftype = (s) => s.isFile() ? "file" : s.isDirectory() ? "directory" : s.isSymbolicLink() ? "symlink" : "other";
const fileInfo = (p) => { const s = lstatSync(p); return { type: ftype(s), size: s.isDirectory() ? 0 : s.size, mtimeMs: s.mtimeMs }; };
const direntType = (e) => e.isFile() ? "file" : e.isDirectory() ? "directory" : e.isSymbolicLink() ? "symlink" : "other";

// The home always launches commands as `sh -c` (it renders shell commands in
// POSIX form regardless of the target's OS). Windows has no `sh` on PATH, so
// prepend Git for Windows' POSIX userland when present: spawned commands then
// resolve sh and the usual coreutils instead of failing with ENOENT.
if (os.platform() === "win32") {
  for (const dir of ["C:\\Program Files\\Git\\usr\\bin", "C:\\Program Files\\Git\\bin"]) {
    if (existsSync(dir)) {
      const key = Object.keys(process.env).find((k) => k.toUpperCase() === "PATH") || "PATH";
      process.env[key] = dir + ";" + (process.env[key] || "");
      break;
    }
  }
}

async function runOnce() {
  const ws = new WebSocket(url);
  ws.binaryType = "arraybuffer";
  const q = [], w = []; let closed = false;
  ws.addEventListener("message", (e) => { const d = Buffer.from(new Uint8Array(e.data)); w.length ? w.shift()(d) : q.push(d); });
  ws.addEventListener("close", () => { closed = true; while (w.length) w.shift()(undefined); });
  const recv = () => new Promise((res, rej) => { if (closed) return rej(new Error("closed")); q.length ? res(q.shift()) : w.push(res); });
  const recvTimeout = (ms) => new Promise((res, rej) => { const t=setTimeout(()=>rej(new Error("recv timeout")),ms); const done=(d)=>{clearTimeout(t);res(d);}; q.length?done(q.shift()):w.push(done); });
  const sendRaw = (b) => ws.send(new Uint8Array(b));
  await new Promise((res, rej) => { ws.addEventListener("open", res); ws.addEventListener("error", () => rej(new Error("ws error"))); ws.addEventListener("close", (e) => rej(new Error("ws closed "+e.code))); });

  const sKp = { priv: xPriv(crypto.randomBytes(32)) }; const eKp = { priv: xPriv(crypto.randomBytes(32)) };
  sKp.pub = xPub(sKp.priv); eKp.pub = xPub(eKp.priv);
  const noise = new Noise(sKp, eKp);
  sendRaw(noise.write(EMPTY));
  const h1 = noise.h.slice();
  const m2 = await recvTimeout(15000);
  if (m2.length !== 192) throw new Error("bad msg2");
  const payload = noise.read(m2);
  if (!Buffer.from(payload.subarray(0,32)).equals(homeKey)) throw new Error("home key mismatch");
  if (!edVerify(homeKey, cat(HOME, noise.rs, h1), payload.subarray(32,96))) throw new Error("home sig invalid");
  const h2 = noise.h.slice();
  sendRaw(noise.write(cat(idPub, edSign(idPriv, cat(MACHINE, sKp.pub, h2)), Buffer.from([0]), NO_SECRET)));
  const [i2r, r2i] = hkdf(noise.ck, EMPTY);
  const send = cipherState(i2r), receive = cipherState(r2i);
  // The home's first transport message is the welcome (this machine's name), not
  // a frame: Link.dial reads it right after msg3. Consume it before framing.
  try { const welcome = await recvTimeout(10000); if (welcome) receive.dec(welcome); } catch {}

  const sendMsg = (obj) => { const msg = Buffer.from(JSON.stringify(obj)); const n = Math.max(1, Math.ceil(msg.length/PIECE)); for (let i=0;i<n;i++){ const slice=msg.subarray(i*PIECE, i*PIECE+PIECE); const fr=Buffer.alloc(1+slice.length); fr[0] = (i+1)*PIECE>=msg.length ? 0 : 1; Buffer.from(slice).copy(fr,1); sendRaw(send.enc(fr)); } };
  const readMsg = async () => { const pieces=[]; for(;;){ const d = await recv(); if (!d) throw new Error("closed"); const fr=receive.dec(d); const tag=fr[0]; pieces.push(fr.subarray(1)); if(tag===0) return JSON.parse(Buffer.concat(pieces).toString("utf8")); } };
  // Stale-link race (see STALE_MS above): resolve with the next frame, or
  // reject when the silence window expires with no jobs in flight — the
  // half-open case a ws "close" event can never catch. While jobs run, the
  // window re-arms (a quiet build emits no inbound frames; reconnecting
  // mid-job would kill its output stream).
  const recvOrStale = () => new Promise((resolve, reject) => {
    if (STALE_MS <= 0) return readMsg().then(resolve, reject);
    let timer;
    const arm = () => { timer = setTimeout(() => {
      if (liveJobs === 0) { try { ws.close(); } catch {} reject(new Error("stale link: no inbound frames for " + Math.round(STALE_MS / 60000) + "min — reconnecting")); }
      else arm();
    }, STALE_MS); };
    arm();
    readMsg().then((m) => { clearTimeout(timer); resolve(m); }, (e) => { clearTimeout(timer); reject(e); });
  });

  sendMsg({ type: "hello", protocol: 3, os: os.platform(), arch: os.arch(), home: os.homedir(), instance: crypto.randomUUID(), processes: [], links: [], version: "0.2.0", capabilities: ["output-file"] });
  log("connected; hello sent");

  const procs = new Map();
  const exitMsg = (id, rec) => { const base = { type:"exit", id, bytes: rec.bytes, lines: rec.lines }; return rec.code === null ? { ...base, code: null, signal: rec.signal } : { ...base, code: rec.code }; };
  for (;;) {
    const msg = await recvOrStale();
    lastActivity = Date.now(); touchActivity();
    if (msg.type === "start") {
      const rec = { bytes: 0, lines: 0, outputFile: msg.outputFile, code: undefined, signal: undefined };
      procs.set(msg.id, rec);
      // The home reads outputFile as soon as `started` lands, so create it (and
      // its parent) up front rather than on first output.
      if (msg.outputFile) { try { mkdirSync(path.dirname(msg.outputFile), { recursive: true }); writeFileSync(msg.outputFile, ""); } catch {} }
      let cwd = msg.cwd || os.homedir();
      if (msg.cwd) {
        // Create a missing project dir before spawn (recursive mkdir is a
        // no-op on an existing dir); a failed mkdir answers `failed` rather
        // than spawning in homedir. Absent msg.cwd keeps the homedir default.
        try { mkdirSync(cwd, { recursive: true }); }
        catch (e) { sendMsg({ type: "failed", id: msg.id, request: "start", message: String(e) }); continue; }
      }
      let p;
      try { p = spawn(msg.argv[0], msg.argv.slice(1), { cwd, env: { ...process.env, ...(msg.env||{}) }, stdio: ["pipe","pipe","pipe"] }); }
      catch (e) { sendMsg({ type:"failed", id: msg.id, request:"start", message: String(e) }); continue; }
      rec.proc = p;
      startJobLease(msg.id);
      sendMsg({ type: "started", id: msg.id, pid: p.pid });
      const onData = (d, stream) => {
        if (rec.outputFile) { try { appendFileSync(rec.outputFile, d); } catch {} } else { sendMsg({ type:"output", id: msg.id, offset: rec.bytes, stream, data: enc(d) }); }
        rec.bytes += d.length; for (let i=0;i<d.length;i++) if (d[i]===10) rec.lines++;
      };
      p.stdout.on("data", (d) => onData(d, "stdout"));
      p.stderr.on("data", (d) => onData(d, "stderr"));
      p.on("error", (e) => sendMsg({ type:"failed", id: msg.id, request:"start", message: String(e) }));
      p.on("exit", (code, sig) => {
        rec.code = code;
        rec.signal = sig;
        sendMsg(exitMsg(msg.id, rec));
      });
      p.once("close", () => finishJobLease(msg.id));
    } else if (msg.type === "attach") {
      const rec = procs.get(msg.id); if (!rec) continue;
      if (rec.outputFile) { try { const buf = readFileSync(rec.outputFile); const slice = buf.subarray(msg.from||0); if (slice.length) sendMsg({ type:"output", id: msg.id, offset: msg.from||0, stream: "stdout", data: enc(slice) }); } catch {} }
      else if (msg.from === 0) { /* nothing to replay; streamed live */ }
      if (rec.code !== undefined || rec.signal !== undefined) sendMsg(exitMsg(msg.id, rec));
    } else if (msg.type === "stdin") {
      const rec = procs.get(msg.id);
      if (!rec || !rec.proc) { sendMsg({ type:"stdin", id: msg.id, req: msg.req, ok:false, message:"no process" }); continue; }
      try { rec.proc.stdin.write(msg.data ? Buffer.from(msg.data, "base64") : undefined); if (msg.data===null) rec.proc.stdin.end(); sendMsg({ type:"stdin", id: msg.id, req: msg.req, ok:true }); }
      catch (e) { sendMsg({ type:"stdin", id: msg.id, req: msg.req, ok:false, message: String(e) }); }
    } else if (msg.type === "kill") { const rec = procs.get(msg.id); if (rec && rec.proc) rec.proc.kill(msg.signal); }
    else if (msg.type === "release") { procs.delete(msg.id); }
    else if (msg.type === "fs") {
      try {
        if (msg.call === "read") {
          let buf = readFileSync(msg.path);
          if (msg.range) buf = buf.subarray(msg.range.offset, msg.range.offset + msg.range.length);
          sendMsg({ type:"fs", req: msg.req, ok:true, result: { info: fileInfo(msg.path), bytes: enc(buf) } });
        } else if (msg.call === "stat") { sendMsg({ type:"fs", req: msg.req, ok:true, result: fileInfo(msg.path) }); }
        else if (msg.call === "list") { sendMsg({ type:"fs", req: msg.req, ok:true, result: readdirSync(msg.path, { withFileTypes:true }).map((e) => ({ name: e.name, type: direntType(e) })) }); }
        else if (msg.call === "remove") { rmSync(msg.path, { recursive:true, force:true }); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else if (msg.call === "mkdir") { mkdirSync(msg.path, { recursive:true }); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else if (msg.call === "write") { writeFileSync(msg.path, Buffer.from(msg.bytes||"", "base64")); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else if (msg.call === "append") { appendFileSync(msg.path, Buffer.from(msg.bytes||"", "base64")); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else if (msg.call === "move") { renameSync(msg.from, msg.to); sendMsg({ type:"fs", req: msg.req, ok:true, result: null }); }
        else { sendMsg({ type:"fs", req: msg.req, ok:false, error:{ kind:"failed", message:"unknown fs call "+msg.call } }); }
      } catch (e) { sendMsg({ type:"fs", req: msg.req, ok:false, error:{ kind: e && e.code === "ENOENT" ? "not_found" : "failed", message: String(e) } }); }
    }
    else if (typeof msg.type === "string" && msg.type.startsWith("peer")) { sendMsg({ type:"peer", req: msg.req, ok:false, message:"worker: peer not implemented" }); }
    else if (msg.type === "hello-refused") { throw new Error("hello refused: " + msg.reason); }
  }
}

if (IDLE_MIN > 0) {
  touchActivity();
  setInterval(() => {
    const idleMs = Date.now() - lastActivity;
    if (idleMs > IDLE_MIN * 60000 && liveJobs === 0) {
      log("backstop: idle " + Math.round(idleMs / 60000) + "min > " + IDLE_MIN + "min — exiting");
      process.exit(0);
    }
  }, Math.min(30000, Math.max(10000, IDLE_MIN * 15000)));
}

// Outer reconnect loop: fixed 3s normally; exponential backoff (3s -> 60s
// cap) while attempts keep failing fast, so a down home does not spam the
// log every 3s. A successful run resets the backoff.
let reconnectDelay = 3000;
for (;;) {
  try { await runOnce(); reconnectDelay = 3000; } catch (e) {
    log("link ended:", e.message);
    reconnectDelay = Math.min(reconnectDelay * 2, 60000);
  }
  await new Promise((r) => setTimeout(r, reconnectDelay));
}
