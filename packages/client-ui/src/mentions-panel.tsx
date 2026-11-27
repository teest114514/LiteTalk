import { useEffect, useMemo, useRef, useState } from "react";
import type { ChatlogExtensionsClient, MentionRecord, NativeContact, NativeThread } from "@agent-wechat/shared";
import { t } from "./i18n.ts";
import { buildPeerCatalog, matchesPeerQuery, peerSearchFields, resolvePeerLabel } from "./peer-search.ts";
import "./wcdb-diff.css";

function mentionSourceLabel(source: string) {
  switch (source) {
    case "agent": return t("mentionHistory.sourceProfile");
    case "wcdb": return t("mentionHistory.sourceWcdb");
    default: return t("mentionHistory.sourceUnknown");
  }
}

export function MentionsPanel({
  client, accountId, contacts, threads, onJumpToMessage,
}: {
  client: ChatlogExtensionsClient;
  accountId: string;
  contacts: readonly NativeContact[];
  threads: readonly NativeThread[];
  onJumpToMessage: (threadId: string, messageId?: string | null) => void;
}) {
  const catalog = useMemo(() => buildPeerCatalog(contacts, threads), [contacts, threads]);
  const byId = useMemo(() => new Map(catalog.map((peer) => [peer.id, peer])), [catalog]);
  const [items, setItems] = useState<MentionRecord[]>([]);
  const [total, setTotal] = useState(0);
  type PageQuery = { threadId?: string; query?: string; cursor?: string; senderId?: string };
  const [nextPages, setNextPages] = useState<PageQuery[]>([]);
  const [kind, setKind] = useState<"" | "direct" | "all">("");
  const [query, setQuery] = useState("");
  const [search, setSearch] = useState({ query: "" });
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState("");
  const request = useRef<AbortController>(null);
  // Add name-resolved requests to the text search. For broad names, page
  // the index and match locally instead of starting an unbounded fan-out.
  const matches = useMemo(() => search.query ? catalog.filter((peer) =>
    matchesPeerQuery(peerSearchFields(peer), search.query) && !matchesPeerQuery([peer.id], search.query),
  ) : [], [catalog, search]);
  const localQuery = matches.length > 4 ? search.query : "";
  const pages = useMemo<PageQuery[]>(() => localQuery ? [{}] : [
    { query: search.query || undefined },
    ...matches.map((peer) => peer.kind === "group" ? { threadId: peer.id } : { query: peer.id, senderId: peer.id }),
  ], [localQuery, search, matches]);
  const pageKey = JSON.stringify(pages);
  const visible = useMemo(() => localQuery ? items.filter((item) => matchesPeerQuery([
    item.summary, item.threadId, item.senderId,
    ...peerSearchFields(byId.get(item.threadId)), ...peerSearchFields(byId.get(item.senderId ?? "")),
  ], localQuery)) : items, [items, byId, localQuery]);

  async function load(more = false) {
    request.current?.abort();
    const controller = new AbortController();
    request.current = controller;
    setBusy(true);
    try {
      const requested = more ? nextPages : pages;
      const results = await Promise.all(requested.map(({ senderId: _, ...params }) => client.listMentions(accountId, {
        ...params, kind: kind || undefined, limit: 50,
      }, controller.signal)));
      if (controller.signal.aborted) return;
      setItems((previous) => {
        const records = new Map((more ? previous : []).map((record) => [record.id, record]));
        results.forEach((page, index) => page.items.forEach((record) => {
          if (!requested[index].senderId || record.senderId === requested[index].senderId) {
            records.set(record.id, record);
          }
        }));
        return [...records.values()].sort((a, b) => b.createdAt - a.createdAt || b.id - a.id);
      });
      setTotal(results[0]?.total ?? 0);
      setNextPages(results.flatMap((page, index) => page.nextCursor ? [{ ...requested[index], cursor: page.nextCursor }] : []));
    } catch (error) {
      if (!controller.signal.aborted) setNotice(error instanceof Error ? error.message : String(error));
    } finally {
      if (!controller.signal.aborted) setBusy(false);
    }
  }

  useEffect(() => {
    setItems([]);
    setNextPages([]);
    setTotal(0);
    setNotice("");
    void load();
    return () => request.current?.abort();
  }, [client, accountId, kind, search, pageKey]);

  async function backfill() {
    if (busy) return;
    request.current?.abort();
    const controller = new AbortController();
    request.current = controller;
    setBusy(true);
    setNotice("");
    try {
      const result = await client.backfillMentions(accountId, controller.signal);
      if (controller.signal.aborted) return;
      setNotice(t("mentionHistory.backfilled", { count: result.indexed }));
      await load();
    } catch (error) {
      if (!controller.signal.aborted) setNotice(error instanceof Error ? error.message : String(error));
    } finally {
      if (!controller.signal.aborted) setBusy(false);
    }
  }

  return <section className="automation-stack">
    <div className="automation-actions">
      <h3>{t("mentionHistory.count", { count: matches.length ? visible.length : total })}</h3>
      <button type="button" className="secondary" onClick={() => void backfill()} disabled={busy}>
        {t("mentionHistory.backfill")}
      </button>
    </div>
    <form className="history-toolbar" onSubmit={(event) => { event.preventDefault(); setSearch({ query: query.trim() }); }}>
      <label className="automation-field">{t("mentionHistory.type")}
        <select value={kind} onChange={(event) => setKind(event.target.value as typeof kind)}>
          <option value="">{t("mentionHistory.allTypes")}</option>
          <option value="direct">{t("mentionHistory.direct")}</option>
          <option value="all">{t("mentionHistory.everyone")}</option>
        </select>
      </label>
      <label className="automation-field history-search">{t("mentionHistory.search")}
        <input type="search" value={query} onChange={(event) => setQuery(event.target.value)}
          placeholder={t("mentionHistory.searchHint")} />
      </label>
      <button type="submit" className="secondary" disabled={busy}>{t("mentionHistory.search")}</button>
    </form>
    {notice && <p role="status">{notice}</p>}
    {localQuery && nextPages.length > 0 && <small className="peer-secondary">{t("mentionHistory.localSearchHelp")}</small>}
    {!busy && !visible.length && <p>{t("mentionHistory.empty")}</p>}
    {visible.map((item) => <article key={item.id} className="automation-card">
      <div className="automation-actions">
        <strong title={item.threadId}>{resolvePeerLabel(item.threadId, catalog)}</strong>
        <span className="status-badge">{t(item.mentionKind === "direct" ? "mentionHistory.direct" : "mentionHistory.everyone")}</span>
      </div>
      {item.senderId && <div title={item.senderId}>{t("mentionHistory.sender", { name: resolvePeerLabel(item.senderId, catalog) })}</div>}
      <small className="peer-secondary" title={item.source}>
        {new Date(item.createdAt * 1000).toLocaleString()} · {mentionSourceLabel(item.source)}
      </small>
      <div>{item.summary}</div>
      <div className="automation-actions">
        <button type="button" className="secondary" onClick={() => onJumpToMessage(item.threadId, item.messageId)}>{t("mentionHistory.jump")}</button>
      </div>
    </article>)}
    {nextPages.length > 0 && <button type="button" className="secondary" onClick={() => void load(true)} disabled={busy}>
      {t("mentionHistory.more")}
    </button>}
  </section>;
}
