import test from "node:test";
import assert from "node:assert/strict";
import { t } from "../src/i18n.ts";
import {
  buildMcpClientConfigJson, buildPeerCatalog, filterPeerCandidates, joinPeerIds,
  matchesPeerQuery, resolvePeerLabel, splitPeerIds,
} from "../src/peer-search.ts";

test("peer search trims and requires every case-insensitive term across fields", () => {
  const fields = ["Mei Chen", "采购负责人", "Weekend Trip", "Mei_Alias", "", null, undefined];
  for (const query of ["mei chen", "采购", "weekend TRIP", "mei_alias", "采购 \t CHEN\n trip", "  "]) {
    assert.ok(matchesPeerQuery(fields, query), query);
  }
  assert.ok(!matchesPeerQuery(fields, "采购 Finance"));
  assert.ok(!matchesPeerQuery([null, undefined], "mei"));
  assert.ok(matchesPeerQuery([], "   "));
});

const catalog = buildPeerCatalog(
  [
    { id: "wxid_mei", displayName: "采购负责人", remark: "采购负责人", nickname: null, alias: null },
    { id: "filehelper", displayName: "Should not override built-in label" },
  ],
  [
    { id: "wxid_mei", kind: "direct", displayName: "Mei Chen" },
    { id: "unusual-id", kind: "group", displayName: "Project Team" },
    { id: "wknd@chatroom", kind: "direct", displayName: "Weekend Trip" },
    { id: "wxid_remote", kind: "direct", displayName: "Remote Person" },
  ],
  [
    { id: "wknd@chatroom", displayName: "Weekend plans", name: "Weekend Trip", remark: "Weekend plans" },
    { id: "old@chatroom", displayName: "old@chatroom", name: "Older Group" },
  ],
  [
    { id: "wxid_mei", displayName: "Mei Chen", alias: "meichen", nickname: "Mei Chen" },
    { id: "unusual-id", displayName: null, alias: "projectgroup" },
    { id: "wxid_remote", displayName: "wxid_remote", alias: "remotealias" },
  ],
);

test("catalog deduplicates IDs and merges richer names and fields", () => {
  assert.equal(catalog.length, new Set(catalog.map((peer) => peer.id)).size);
  const mei = catalog.find((peer) => peer.id === "wxid_mei");
  assert.equal(mei.displayName, "采购负责人");
  assert.equal(mei.remark, "采购负责人");
  assert.equal(mei.nickname, "Mei Chen");
  assert.equal(mei.alias, "meichen");
  assert.equal(mei.secondaryLabel, t("contactsUi.nicknameValue", { name: "Mei Chen" }));
  assert.equal(resolvePeerLabel("wknd@chatroom", catalog), "Weekend plans");
  assert.equal(resolvePeerLabel("old@chatroom", catalog), "Older Group");
  assert.equal(resolvePeerLabel("wxid_remote", catalog), "Remote Person");
  assert.equal(resolvePeerLabel("filehelper", catalog), t("threadPreview.fileTransfer"));
  assert.equal(resolvePeerLabel("filehelper", []), t("threadPreview.fileTransfer"));
  assert.equal(resolvePeerLabel("unknown", catalog), "unknown");
});

test("mode filtering excludes groups and File Transfer from contacts", () => {
  assert.deepEqual(filterPeerCandidates(catalog, "contacts", "").map((peer) => peer.id), ["wxid_mei", "wxid_remote"]);
  assert.deepEqual(filterPeerCandidates(catalog, "groups", "").map((peer) => peer.id), ["unusual-id", "wknd@chatroom", "old@chatroom"]);
  assert.equal(filterPeerCandidates(catalog, "all", " ").length, catalog.length);
  assert.equal(filterPeerCandidates(catalog, "all", "filehelper")[0]?.kind, "system");
  assert.deepEqual(filterPeerCandidates(catalog, "contacts", "MEI 负责人 meichen").map((peer) => peer.id), ["wxid_mei"]);
  assert.deepEqual(filterPeerCandidates(catalog, "groups", "plans Trip").map((peer) => peer.id), ["wknd@chatroom"]);
});

test("MCP config is indented, has the right transport and preserves JSON escaping", () => {
  const config = buildMcpClientConfigJson("https://example.test/mcp", 'quoted"token');
  assert.match(config, /\n  "mcpServers"/);
  assert.deepEqual(JSON.parse(config), { mcpServers: { "agent-wechat": {
    type: "http", url: "https://example.test/mcp", headers: { Authorization: 'Bearer quoted"token' },
  } } });
  assert.ok(JSON.parse(buildMcpClientConfigJson("https://example.test/mcp", "test", "agent-wechat-remote"))
    .mcpServers["agent-wechat-remote"]);
});

test("CSV peer IDs are trimmed, deduplicated and round-trip", () => {
  const ids = ["wxid_mei", "wknd@chatroom", "filehelper"];
  assert.deepEqual(splitPeerIds(" wxid_mei，wknd@chatroom；\nfilehelper, wxid_mei | "), ids);
  assert.equal(joinPeerIds([" wxid_mei ", "", ...ids]), ids.join(","));
  assert.deepEqual(splitPeerIds(joinPeerIds(ids)), ids);
  assert.deepEqual(splitPeerIds("  ,"), []);
  assert.equal(joinPeerIds([]), "");
});
