import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const helper = path.resolve("ansible/roles/opencode/files/slim-local-merge.py");
test("local profile merge uses rendered allow-list and strips internal metadata", () => {
  const root = mkdtempSync(path.join(tmpdir(), "slim-merge-"));
  try {
    const cfg = path.join(root, ".config/opencode");
    mkdirSync(cfg, { recursive: true });
    const base = path.join(cfg, "oh-my-opencode-slim.json.fleet");
    const dest = path.join(cfg, "oh-my-opencode-slim.json");
    const local = path.join(cfg, "oh-my-opencode-slim.local.json");
    writeFileSync(base, JSON.stringify({ _fleet_model_allowlist: { fixer: ["p/a", "p/b"] }, agents: { fixer: { model: "p/a", variant: "high" } } }));
    writeFileSync(path.join(cfg, "oh-my-opencode-slim.models.json"), JSON.stringify({ fixer: ["p/a", "p/b"] }));
    writeFileSync(local, JSON.stringify({ agents: { fixer: "p/b" } }));
    const home = root;
    const result = spawnSync("python3", [helper, "--base", base, "--dest", dest, "--local", local], { env: { ...process.env, HOME: home }, encoding: "utf8" });
    assert.equal(result.status, 0, result.stderr);
    const output = JSON.parse(readFileSync(dest, "utf8"));
    assert.equal(output.agents.fixer.model, "p/b");
    assert.equal("_fleet_model_allowlist" in output, false);
    writeFileSync(local, JSON.stringify({ agents: { fixer: "unknown/x" } }));
    const bad = spawnSync("python3", [helper, "--base", base, "--dest", dest, "--local", local], { env: { ...process.env, HOME: home }, encoding: "utf8" });
    assert.notEqual(bad.status, 0);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

// Source-level checks ensure the Windows sync consumes the active rendered
// profile instead of only copying the static repository fallback.
test("WSL-to-Windows profile propagation copies rendered profile", () => {
  const source = readFileSync("setup/lib.sh", "utf8");
  assert.match(source, /HOME\/\.config\/opencode\/oh-my-opencode-slim\.json/);
});

// Windows' shell implementation remains a separately tracked follow-up; the
// Linux/WSL Ansible role owns the current fleet-generated profile contract.
