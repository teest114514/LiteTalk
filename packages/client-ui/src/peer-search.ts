import type { NativeContact, NativeGroup, NativeThread } from "@agent-wechat/shared";
import { t } from "./i18n.ts";

export function matchesPeerQuery(
  fields: ReadonlyArray<string | null | undefined>,
  query: string,
): boolean {
  const trimmed = query.trim();
  if (!trimmed) return true;
  const text = fields.filter(Boolean).join(" ").toLowerCase();
  return trimmed.toLowerCase().split(/\s+/).every((term) => text.includes(term));
}

export type PeerCandidate = {
  id: string;
  kind: "contact" | "group" | "system";
  displayName: string;
  remark?: string | null;
  nickname?: string | null;
  alias?: string | null;
  roomDisplayName?: string | null;
  secondaryLabel?: string;
};

export type PeerMode = "contacts" | "groups" | "all";

const FILE_HELPER: PeerCandidate = {
  id: "filehelper",
  kind: "system",
  get displayName() { return t("threadPreview.fileTransfer"); },
  secondaryLabel: "filehelper",
};

export function buildPeerCatalog(
  contacts: readonly NativeContact[],
  threads: readonly NativeThread[],
  extraGroups: readonly NativeGroup[] = [],
  extraContacts: readonly NativeContact[] = [],
): PeerCandidate[] {
  const peers = new Map([[FILE_HELPER.id, FILE_HELPER]]);
  function merge(id: string, group: boolean, fields: Partial<Omit<PeerCandidate, "displayName">> & { displayName?: string | null }) {
    if (id === FILE_HELPER.id) return;
    const old = peers.get(id);
    const kind = group || old?.kind === "group" || id.endsWith("@chatroom") ? "group" : "contact";
    const remark = fields.remark || old?.remark;
    const nickname = fields.nickname || old?.nickname;
    const roomDisplayName = fields.roomDisplayName || old?.roomDisplayName;
    const alias = fields.alias || old?.alias;
    const name = fields.displayName?.trim();
    const displayName = remark || (name && name !== id ? name : null)
      || roomDisplayName || nickname || old?.displayName || id;
    peers.set(id, {
      id, kind, displayName, remark, nickname, alias, roomDisplayName,
      get secondaryLabel() {
        return kind === "group" ? t("peerPicker.group")
          : remark && nickname && remark !== nickname ? t("contactsUi.nicknameValue", { name: nickname }) : undefined;
      },
    });
  }

  for (const thread of threads) merge(thread.id, thread.kind === "group", { displayName: thread.displayName });
  for (const contact of [...extraContacts, ...contacts]) merge(contact.id, false, contact);
  for (const group of extraGroups) {
    merge(group.id, true, { ...group, roomDisplayName: group.name });
  }
  return [...peers.values()];
}

export function peerSearchFields(peer?: PeerCandidate): ReadonlyArray<string | null | undefined> {
  return peer ? [peer.displayName, peer.remark, peer.nickname, peer.alias, peer.roomDisplayName, peer.id] : [];
}

export function filterPeerCandidates(
  candidates: readonly PeerCandidate[],
  mode: PeerMode,
  query: string,
): PeerCandidate[] {
  return candidates.filter((peer) =>
    (mode === "all" || peer.kind === (mode === "contacts" ? "contact" : "group"))
      && matchesPeerQuery(peerSearchFields(peer), query),
  );
}

export function resolvePeerLabel(id: string, catalog: readonly PeerCandidate[]): string {
  return catalog.find((peer) => peer.id === id)?.displayName
    || (id === FILE_HELPER.id ? FILE_HELPER.displayName : id);
}

export function buildMcpClientConfigJson(endpoint: string, token: string, serverName = "agent-wechat"): string {
  return JSON.stringify({
    mcpServers: {
      [serverName]: { type: "http", url: endpoint, headers: { Authorization: `Bearer ${token}` } },
    },
  }, null, 2);
}

export function splitPeerIds(raw: string): string[] {
  return [...new Set(raw.split(/[,，;；|\r\n]/).map((id) => id.trim()).filter(Boolean))];
}

export function joinPeerIds(ids: readonly string[]): string {
  return splitPeerIds(ids.join(",")).join(",");
}
