// Contract tests for worker activity/lease events and formatting.
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const source = await readFile(path.join(repo, "setup/opencode/machine-worker.mjs"), "utf8");

test("worker lease tracks concurrent starts and exits with a quiet-job heartbeat", () => {
  assert.match(source, /const activeJobs = new Set\(\)/);
  assert.match(source, /worker-activity\.jobs\.\$\{process\.pid\}/);
  assert.match(source, /activeJobs\.add\(id\)/);
  assert.match(source, /activeJobs\.delete\(id\)/);
  assert.match(source, /startJobLease\(msg\.id\)/);
  assert.match(source, /finishJobLease\(msg\.id\)/);
  assert.match(source, /p\.once\("close", \(\) => finishJobLease\(msg\.id\)\)/);
  assert.match(source, /if \(activeJobs\.size > 0\) publishJobLease\(\)/);
});

test("single instance per home: exclusive pid lock, duplicate exits, stale lock stolen", () => {
  assert.match(source, /WORKER_SINGLETON !== "0"/);
  assert.match(source, /machine-worker\.lock/);
  assert.match(source, /openSync\(lockPath, "wx"\)/);
  assert.match(source, /process\.kill\(holder, 0\)/);
  assert.match(source, /another worker \(pid/);
});

test("lease writes are atomic and private, and daemon exit clears stale state", () => {
  assert.match(source, /writeFileSync\(tmp, body, \{ mode: 0o600 \}\)/);
  assert.match(source, /renameSync\(tmp, JOB_LEASE_FILE\)/);
  assert.match(source, /rmSync\(JOB_LEASE_FILE, \{ force: true \}\)/);
});
