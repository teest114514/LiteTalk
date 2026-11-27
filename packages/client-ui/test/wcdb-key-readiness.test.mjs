import assert from "node:assert/strict";
import test from "node:test";
import { ChatlogExtensionsClient } from "../../shared/src/chatlog-extensions.ts";
import { parseWcdbXorKey, wcdbReadinessSteps } from "../src/wcdb-key-readiness.ts";

const ready = {
  platform: "macos",
  dataDir: "/local/fixture & space",
  databaseKey: { present: true, verifiedDatabases: 18, totalDatabases: 18, keysFile: "/local/all_keys.json" },
  imageKey: { present: true, verified: true, method: "local", templateAvailable: true, updatedAt: "2026-01-01T00:00:00Z" },
  guidance: [],
};

test("WCDB readiness reads the selected, account-scoped local profile", async () => {
  const { signal } = new AbortController();
  const client = new ChatlogExtensionsClient("http://127.0.0.1:6174/", "test-token", async (url, init) => {
    const path = new URL(url);
    assert.equal(path.pathname, "/v1/accounts/profile%2Fa/wcdb-sync/keys/status");
    assert.equal(path.searchParams.get("nativeDataDir"), ready.dataDir);
    assert.equal(init.method, "GET");
    assert.equal(init.body, undefined);
    assert.equal(init.signal, signal);
    return Response.json(ready);
  });
  assert.deepEqual(await client.getWcdbKeyReadiness("profile/a", { nativeDataDir: ready.dataDir }, signal), ready);
});

test("saving a WCDB image key uses PUT with write-only JSON fields", async () => {
  const { signal } = new AbortController();
  const body = { imgKey: "synthetic-key-01", xorKey: 0, nativeDataDir: ready.dataDir };
  const client = new ChatlogExtensionsClient("http://127.0.0.1:6174", "test-token", async (url, init) => {
    assert.equal(new URL(url).pathname, "/v1/accounts/profile%2Fa/wcdb-sync/keys/image");
    assert.equal(init.method, "PUT");
    assert.equal(init.headers.authorization, "Bearer test-token");
    assert.equal(init.headers["content-type"], "application/json");
    assert.deepEqual(JSON.parse(init.body), body);
    assert.equal(init.signal, signal);
    return Response.json(ready);
  });
  const result = await client.saveWcdbImageKey("profile/a", body, signal);
  assert.deepEqual(result, ready);
  assert.ok(!JSON.stringify(result).includes(body.imgKey));
});

test("the checklist gates database coverage, tracks sample readiness, and reports sync separately", () => {
  const running = { configured: true, running: true };
  assert.deepEqual(wcdbReadinessSteps(null, null), ["active", "pending", "pending", "pending"]);
  assert.deepEqual(wcdbReadinessSteps(ready, running), ["done", "done", "done", "done"]);
  const partial = {
    ...ready,
    databaseKey: { ...ready.databaseKey, verifiedDatabases: 17 },
    imageKey: { ...ready.imageKey, verified: false, templateAvailable: false },
  };
  assert.deepEqual(wcdbReadinessSteps(partial, running), ["done", "active", "active", "done"]);
  assert.deepEqual(wcdbReadinessSteps(ready, { configured: false, running: true }), ["done", "done", "done", "active"]);
  assert.deepEqual(wcdbReadinessSteps({
    ...ready, databaseKey: { ...ready.databaseKey, verifiedDatabases: 0, totalDatabases: 0 },
  }, running), ["done", "active", "done", "done"]);
  assert.deepEqual(wcdbReadinessSteps({
    ...ready, databaseKey: { ...ready.databaseKey, totalDatabases: 0 },
  }, running), ["done", "done", "done", "done"]);
});

test("XOR override accepts decimal and hex bytes, not arbitrary numbers", () => {
  for (const [text, expected] of [[" ", undefined], ["0", 0], [" 0x5a ", 90], ["255", 255], ["0XFF", 255]]) {
    assert.equal(parseWcdbXorKey(text), expected);
  }
  for (const text of ["-1", "256", "0x100", "1.5", "1e2", "0xzz"]) {
    assert.equal(parseWcdbXorKey(text), null);
  }
});
