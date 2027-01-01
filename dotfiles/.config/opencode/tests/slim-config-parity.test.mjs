// slim config parity — the static opencode asset and the ansible-rendered
// template must agree on the delegation-critical keys. Ansible-rendered hosts
// (roles/opencode) read the .j2, fresh-install/dotfilesup fall back to the
// static file; a drift here silently keeps presets/routing on half the fleet.
//
// Run: node --test dotfiles/.config/opencode/tests/*.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, "..", "..", "..", ".."); // -> repo root
const STATIC = path.join(here, "..", "oh-my-opencode-slim.json");
const TEMPLATE = path.join(
  repo,
  "ansible/roles/opencode/templates/oh-my-opencode-slim.json.j2",
);

async function read(p) {
  return readFile(p, "utf8");
}

test("both slim configs drop the redundant cloud preset", async () => {
  for (const p of [STATIC, TEMPLATE]) {
    const text = await read(p);
    assert.ok(
      !/"presets"\s*:/.test(text),
      `${p} must not declare a "presets" block`,
    );
  }
});

test("both slim configs set sessionPresetRouting:false", async () => {
  for (const p of [STATIC, TEMPLATE]) {
    const text = await read(p);
    assert.ok(
      /"sessionPresetRouting"\s*:\s*false/.test(text),
      `${p} must set "sessionPresetRouting": false`,
    );
  }
});

test("both slim configs keep replaceBuiltinSubagents + freshForIndependentWork", async () => {
  for (const p of [STATIC, TEMPLATE]) {
    const text = await read(p);
    assert.ok(/"replaceBuiltinSubagents"\s*:\s*true/.test(text), p);
    assert.ok(/"freshForIndependentWork"\s*:\s*true/.test(text), p);
  }
});

test("cloud-security-expert uses the non-Claude GLM 5.4 Uncensored model", async () => {
  for (const p of [STATIC, TEMPLATE]) {
    const text = await read(p);
    const m = text.match(
      /"cloud-security-expert"\s*:\s*\{[\s\S]*?"model"\s*:\s*"([^"]+)"/,
    );
    assert.equal(
      m?.[1],
      "magnetapi/glm-5.4-uncensored",
      `${p} cloud-security-expert model`,
    );
  }
});
