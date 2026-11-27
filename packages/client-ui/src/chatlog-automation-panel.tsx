import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import {
  isNativeTombstone,
  type ChatlogExtensionsClient,
  type KeywordPushConfig,
  type KeywordPushLog,
  type McpSettingsStatus,
  type McpTestResult,
  type NativeContact,
  type NativeGroup,
  type ScheduledSummariesResponse,
  type ScheduledSummaryJob,
  type ScheduledSummaryRule,
  type SummaryJobFilters,
  type SummaryLlmConfig,
  type SummaryLlmTestResult,
} from "@agent-wechat/shared";
import type { Connection } from "./connection.ts";
import { t } from "./i18n.ts";
import { PeerMultiPicker } from "./peer-multi-picker.tsx";
import {
  buildMcpClientConfigJson, buildPeerCatalog, joinPeerIds, matchesPeerQuery, peerSearchFields,
  resolvePeerLabel, splitPeerIds, type PeerCandidate,
} from "./peer-search.ts";
import "./wcdb-diff.css";

const EMPTY_PUSH: KeywordPushConfig = {
  paused: true, keywords: "", keywordMode: "text", notifyMode: "post", nativeTargets: "", postUrl: "",
  beforeCount: 0, afterCount: 0, forwardAll: false, forwardContacts: "", forwardChatrooms: "",
  effectiveAt: 0, updatedAt: "",
};
const newRule = (): ScheduledSummaryRule => ({
  id: "", name: "", enabled: true, timezone: "Asia/Shanghai", schedule: "daily", timeHhmm: "21:00",
  weekday: 1, hours: 24, windowKind: "previous_cycle", autoSend: false, sources: [],
  recipients: ["filehelper"], focus: "", combined: true, nextAt: 0, updatedAt: "",
});
const summaryLimit = 100;
const historyStatuses = ["sent", "none", "partial", "failed"] as const;
const tabs = ["mcp", "push", "summary"] as const;
type Tab = typeof tabs[number];
type PeerOptions = { catalog: readonly PeerCandidate[]; onRemoteSearch: (query: string) => Promise<void> };
type Context = { client: ChatlogExtensionsClient; accountId: string; peers: PeerOptions; isCurrent: () => boolean };
type TestFailure = { error: string };
const errorText = (error: unknown) => error instanceof Error ? error.message : String(error);
const time = (seconds: number) => new Date(seconds * 1000).toLocaleString();

export async function copyToClipboard(text: string): Promise<boolean> {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    const active = document.activeElement;
    const area = document.createElement("textarea");
    area.value = text;
    area.readOnly = true;
    area.style.cssText = "position:fixed;left:-9999px;top:0";
    // Stay inside the dialog so that native dialog focus restrictions also work.
    (active?.closest("[role=dialog],dialog") ?? document.body).append(area);
    try {
      area.select();
      return document.execCommand("copy");
    } catch {
      return false;
    } finally {
      area.remove();
      if (active instanceof HTMLElement) active.focus({ preventScroll: true });
    }
  }
}

function CopyButton({ value, children }: { value: string; children: ReactNode }) {
  const [feedback, setFeedback] = useState<"copied" | "copyFailed">();
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined);
  useEffect(() => {
    setFeedback(undefined);
    return () => clearTimeout(timer.current);
  }, [value]);
  return <button type="button" className="secondary" disabled={!value} onClick={async () => {
    const copied = await copyToClipboard(value);
    clearTimeout(timer.current);
    setFeedback(copied ? "copied" : "copyFailed");
    timer.current = setTimeout(() => setFeedback(undefined), 1800);
  }}>{feedback ? t(feedback === "copied" ? "desktopUi.copied" : "automation.copyFailed") : children}</button>;
}

function PeerName({ id, catalog }: { id: string; catalog: readonly PeerCandidate[] }) {
  const name = resolvePeerLabel(id, catalog);
  return <span><span>{name}</span>{name !== id && <small className="peer-secondary">{id}</small>}</span>;
}

function Checkbox({ checked, onChange, children }: { checked: boolean; onChange: (value: boolean) => void; children: ReactNode }) {
  return <label className="automation-check"><input type="checkbox" checked={checked}
    onChange={(event) => onChange(event.target.checked)} />{children}</label>;
}

function Badge({ children, tone }: { children: ReactNode; tone?: "good" | "bad" | "warn" }) {
  return <span className="status-badge" data-tone={tone}>{children}</span>;
}

function ActionNotice({ notice }: { notice: { text: string; error: boolean } | null }) {
  return notice && <div className={notice.error ? "connection-error" : "banner"}
    role={notice.error ? "alert" : "status"}>{notice.text}</div>;
}

// Lock synchronously: disabling a rendered button alone does not guard a second submission.
function useAction(isCurrent: Context["isCurrent"]) {
  const pending = useRef(false);
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState<{ text: string; error: boolean } | null>(null);
  async function run(action: () => Promise<string | void>, send = false) {
    if (pending.current || !isCurrent()) return;
    pending.current = true;
    setBusy(true);
    setNotice(null);
    try {
      const message = await action();
      if (message) setNotice({ text: message, error: false });
    } catch (error) {
      const detail = errorText(error);
      setNotice({ text: send ? t("automation.sendUnknown", { detail }) : detail, error: true });
    } finally {
      pending.current = false;
      setBusy(false);
    }
  }
  return { busy, notice, run };
}

function mergeRows<T extends { id: string }>(previous: T[], rows: T[]) {
  return [...new Map([...previous, ...rows].map((item) => [item.id, item])).values()];
}

function usePeers(connection: Connection, accountId: string): PeerOptions {
  const session = connection.session;
  const state = useSyncExternalStore(session.subscribe, session.snapshot);
  const [groups, setGroups] = useState<NativeGroup[]>([]);
  const [contacts, setContacts] = useState<NativeContact[]>([]);
  const lifetime = useRef<AbortController>(null);
  const inFlight = useRef(new Map<string, Promise<void>>());
  const load = useCallback((query: string) => {
    const signal = lifetime.current?.signal;
    if (!signal || signal.aborted || session.snapshot().account !== accountId) return Promise.resolve();
    const pending = inFlight.current.get(query);
    if (pending) return pending;
    const options = { limit: 200, ...(query ? { query } : {}) };
    const current = () => !signal.aborted && session.snapshot().account === accountId;
    const request = Promise.allSettled([
      session.client.groups(accountId, options, signal).then((page) => {
        if (current()) setGroups((previous) => mergeRows(previous, page.items.filter((row): row is NativeGroup => !isNativeTombstone(row))));
      }),
      session.client.contacts(accountId, { ...options, relation: "all" }, signal).then((page) => {
        if (current()) setContacts((previous) => mergeRows(previous, page.items.filter((row): row is NativeContact => !isNativeTombstone(row))));
      }),
    ]).then((results) => {
      const failure = results.find((result) => result.status === "rejected");
      if (failure && current()) throw failure.reason;
    }).finally(() => {
      if (inFlight.current.get(query) === request) inFlight.current.delete(query);
    });
    inFlight.current.set(query, request);
    return request;
  }, [session, accountId]);

  useEffect(() => {
    const controller = new AbortController();
    lifetime.current = controller;
    void load("").catch(() => { /* Cached peers remain available; search reports its own errors. */ });
    return () => { controller.abort(); inFlight.current.clear(); };
  }, [load]);

  const catalog = useMemo(() => buildPeerCatalog(
    state.account === accountId ? state.contacts : [],
    state.account === accountId ? state.threads : [],
    groups, contacts,
  ), [state.account, accountId, state.contacts, state.threads, groups, contacts]);
  return { catalog, onRemoteSearch: load };
}

export function ChatlogAutomationPanel({ connection, client, accountId }: {
  connection: Connection;
  client: ChatlogExtensionsClient;
  accountId: string;
}) {
  const peers = usePeers(connection, accountId);
  const tabLabels = { mcp: t("automation.mcp"), push: t("automation.push"), summary: t("automation.summary") };
  const [tab, setTab] = useState<Tab>("mcp");
  const context = { client, accountId, peers, isCurrent: () => connection.session.snapshot().account === accountId };
  const [visited, setVisited] = useState<Tab[]>(["mcp"]);
  return <div className="automation-panel">
    <div className="automation-actions" role="group" aria-label={t("automation.title")}>
      {tabs.map((item) => <button type="button" key={item} aria-pressed={tab === item}
        className={tab === item ? "continue-button" : "secondary"}
        onClick={() => { setTab(item); setVisited((previous) => previous.includes(item) ? previous : [...previous, item]); }}>
        {tabLabels[item]}
      </button>)}
    </div>
    <div hidden={tab !== "mcp"}><McpPanel {...context} /></div>
    {visited.includes("push") && <div hidden={tab !== "push"}><PushPanel {...context} /></div>}
    {visited.includes("summary") && <div hidden={tab !== "summary"}><SummaryPanel {...context} /></div>}
  </div>;
}

function httpsOrigin(value: string): string | null {
  // Mirrors the origin-only input expected by the API; never append /mcp to a URL with credentials or a path.
  const trimmed = value.trim().replace(/\/+$/, "");
  if (!/^https:\/\/[^@/?#\\\s]+$/.test(trimmed) || trimmed.length > 256) return null;
  try { return new URL(trimmed).origin; } catch { return null; }
}

function mcpStepLabel(name: string) {
  switch (name) {
    case "auth": return t("automation.stepAuth");
    case "config": return t("automation.stepConfig");
    case "initialize": return t("automation.stepInitialize");
    case "ping": return t("automation.stepPing");
    case "tools/list": return t("automation.stepToolsList");
    default: return name;
  }
}

function McpTestDetails({ result }: { result: McpTestResult | TestFailure }) {
  return <div className="test-result-box" role="status">
    <Badge tone={"ok" in result && result.ok ? "good" : "bad"}>
      {t("ok" in result && result.ok ? "automation.success" : "automation.failure")}
    </Badge>
    {"ok" in result && <>
      <div>{result.endpoint}</div>
      <div>{result.latencyMs} ms{result.httpStatus != null && ` · HTTP ${result.httpStatus}`}
        {" · "}{t("automation.protocol", { version: result.protocolVersion ?? "—" })}
        {" · "}{t("automation.toolsCount", { count: result.toolCount })}
        {" · "}{t(result.writesEnabled ? "automation.writesOn" : "automation.writesOff")}</div>
      <ul>{result.steps.map((step) => <li key={step.name} title={step.name}>
        {step.ok ? "✓" : "✗"} {mcpStepLabel(step.name)}{step.detail ? `: ${step.detail}` : ""}
      </li>)}</ul>
    </>}
    {result.error && <div>{result.error}</div>}
  </div>;
}

function McpCredentials({ endpoint, token, target, busy, rotate }: {
  endpoint: string; token: string; target: "local" | "remote"; busy: boolean; rotate: () => void;
}) {
  const config = endpoint && token ? buildMcpClientConfigJson(endpoint, token, `agent-wechat-${target}`) : "";
  return <>
    <div className="automation-stack">
      <span>{t("automation.endpoint")}: <code>{endpoint || "—"}</code></span>
      <div className="automation-actions">
        <CopyButton value={endpoint}>{t("automation.copyEndpoint")}</CopyButton>
      </div>
      <span>{t("automation.token")}: {token ? <span aria-label={t("automation.tokenHidden")}>••••••••</span> : "—"}</span>
      <div className="automation-actions">
        <CopyButton value={token}>{t("automation.copyToken")}</CopyButton>
        <button type="button" className="secondary" disabled={busy} onClick={rotate}>
          {t(target === "local" ? "automation.rotateLocal" : "automation.rotateRemote")}
        </button>
      </div>
    </div>
    {config && <>
      <details><summary>{t("automation.configJson")}</summary><pre>{config}</pre></details>
      <div className="automation-actions">
        <CopyButton value={config}>{t(target === "local" ? "automation.copyLocal" : "automation.copyRemote")}</CopyButton>
      </div>
    </>}
  </>;
}

function McpPanel({ client, accountId, isCurrent }: Context) {
  const [saved, setSaved] = useState<McpSettingsStatus>();
  const [draft, setDraft] = useState({ enabled: false, writesEnabled: false, remoteEnabled: false });
  const [origin, setOrigin] = useState("");
  const [results, setResults] = useState<Partial<Record<"local" | "remote", McpTestResult | TestFailure>>>({});
  const [loadError, setLoadError] = useState("");
  const { busy, notice, run } = useAction(isCurrent);

  function apply(settings: McpSettingsStatus) {
    setSaved(settings);
    setDraft({ enabled: settings.enabled, writesEnabled: settings.writesEnabled, remoteEnabled: settings.remoteEnabled });
    setOrigin(settings.remoteOrigin || settings.chatlogRemoteOrigin || "");
    setResults({});
  }

  useEffect(() => {
    const controller = new AbortController();
    void client.getMcpSettings(accountId, controller.signal).then((settings) => {
      if (!controller.signal.aborted) apply(settings);
    }).catch((error) => { if (!controller.signal.aborted) setLoadError(errorText(error)); });
    return () => controller.abort();
  }, [client, accountId]);

  if (!saved) return loadError ? <div role="alert">{loadError}</div> : <p role="status">{t("automation.loading")}</p>;
  const originCandidate = httpsOrigin(origin);
  const effectiveRemoteEndpoint = origin.trim() ? (originCandidate ? `${originCandidate}/mcp` : "") : saved.remoteEndpoint;
  const dirty = draft.enabled !== saved.enabled || draft.writesEnabled !== saved.writesEnabled
    || draft.remoteEnabled !== saved.remoteEnabled || origin.trim().replace(/\/+$/, "") !== saved.remoteOrigin;
  const invalidOrigin = !!origin.trim() && !originCandidate;
  function rotate(target: "local" | "remote") {
    void run(async () => {
      const next = await client.updateMcpSettings(accountId, target === "local" ? { rotateLocalToken: true } : { rotateRemoteToken: true });
      setSaved(next);
      setResults({});
      return t("automation.tokenRotated");
    });
  }
  function test(target: "local" | "remote") {
    void run(async () => {
      setResults((previous) => ({ ...previous, [target]: undefined }));
      try {
        const result = await client.testMcpConnection(accountId, target === "local"
          ? { target } : { target, remoteOrigin: origin.trim() || undefined });
        setResults((previous) => ({ ...previous, [target]: result }));
      } catch (error) {
        setResults((previous) => ({ ...previous, [target]: { error: errorText(error) } }));
      }
    });
  }

  return <div className="automation-stack">
    <ActionNotice notice={notice} />
    <div className="automation-actions">
      <button type="button" className="secondary" disabled={busy} onClick={() => void run(async () => {
        apply(await client.importMcpFromChatlog(accountId));
        return t("automation.imported");
      })}>{t("automation.importMcp")}</button>
      <button type="button" className="continue-button" disabled={busy || invalidOrigin} onClick={() => void run(async () => {
        apply(await client.updateMcpSettings(accountId, { ...draft, remoteOrigin: origin.trim() }));
        return t("automation.saved");
      })}>{t("automation.saveMcp")}</button>
    </div>
    <fieldset className="automation-card" disabled={busy}>
      <legend>{t("automation.localMcp")}</legend>
      <Checkbox checked={draft.enabled} onChange={(enabled) => setDraft({ ...draft, enabled })}>{t("automation.enableLocal")}</Checkbox>
      <Checkbox checked={draft.writesEnabled} onChange={(writesEnabled) => setDraft({ ...draft, writesEnabled })}>{t("automation.enableWrites")}</Checkbox>
      <McpCredentials target="local" endpoint={saved.localEndpoint} token={saved.localToken} busy={busy} rotate={() => rotate("local")} />
      <small className="peer-secondary">{t("automation.localHelp")}{dirty && <> {t("automation.localUnsavedHelp")}</>}</small>
      <div className="automation-actions">
        <button type="button" className="secondary" onClick={() => test("local")}>{t("automation.testLocal")}</button>
      </div>
      {results.local && <McpTestDetails result={results.local} />}
    </fieldset>
    <fieldset className="automation-card" disabled={busy}>
      <legend>{t("automation.remoteMcp")}</legend>
      <Checkbox checked={draft.remoteEnabled} onChange={(remoteEnabled) => setDraft({ ...draft, remoteEnabled })}>{t("automation.enableRemote")}</Checkbox>
      <label className="automation-field">{t("automation.remoteOrigin")}
        <input type="url" value={origin} placeholder="https://wechat.example.com" aria-invalid={invalidOrigin}
          onChange={(event) => { setOrigin(event.target.value); setResults((previous) => ({ ...previous, remote: undefined })); }} />
      </label>
      {invalidOrigin && <small role="alert">{t("automation.invalidOrigin")}</small>}
      <McpCredentials target="remote" endpoint={effectiveRemoteEndpoint} token={saved.remoteToken} busy={busy} rotate={() => rotate("remote")} />
      <small className="peer-secondary">{t("automation.remoteHelp")}</small>
      <div className="automation-actions">
        <button type="button" className="secondary" disabled={invalidOrigin}
          onClick={() => test("remote")}>{t("automation.testRemote")}</button>
      </div>
      {results.remote && <McpTestDetails result={results.remote} />}
    </fieldset>
    {!!saved.tools.length && <details>
      <summary>{t("automation.toolsCount", { count: saved.tools.length })}</summary>
      <ul>{saved.tools.map((tool) => <li key={tool.name}><strong>{tool.name}</strong>: {tool.description}</li>)}</ul>
    </details>}
  </div>;
}

function pushChannelLabel(channel: string) {
  switch (channel) {
    case "native_wechat": return t("automation.wechatChannel");
    case "post": return t("automation.webhook");
    default: return t("automation.unknownChannel");
  }
}

function PushPanel({ client, accountId, peers, isCurrent }: Context) {
  const [config, setConfig] = useState(EMPTY_PUSH);
  const [saved, setSaved] = useState<KeywordPushConfig>();
  const [hasHook, setHasHook] = useState(false);
  const [logs, setLogs] = useState<KeywordPushLog[]>([]);
  const [loadError, setLoadError] = useState("");
  const { busy, notice, run } = useAction(isCurrent);

  const loadLogs = useCallback(async (signal?: AbortSignal) => {
    try {
      const result = await client.listKeywordPushLogs(accountId, 30, signal);
      if (!signal?.aborted) setLogs(result.items);
    } catch (error) {
      if (!signal?.aborted) setLoadError(errorText(error));
    }
  }, [client, accountId]);
  useEffect(() => {
    const controller = new AbortController();
    void client.getKeywordPushConfig(accountId, controller.signal).then((response) => {
      if (controller.signal.aborted) return;
      setConfig(response.config); setSaved(response.config); setHasHook(response.chatlogHasHook);
    }).catch((error) => { if (!controller.signal.aborted) setLoadError(errorText(error)); });
    void loadLogs(controller.signal);
    return () => controller.abort();
  }, [client, accountId, loadLogs]);

  const notifyModes = new Set(splitPeerIds(config.notifyMode));
  function change<K extends keyof KeywordPushConfig>(key: K, value: KeywordPushConfig[K]) {
    setConfig((previous) => ({ ...previous, [key]: value }));
  }
  function toggleMode(mode: "native_wechat" | "post", enabled: boolean) {
    if (enabled) notifyModes.add(mode); else notifyModes.delete(mode);
    change("notifyMode", joinPeerIds([...notifyModes]));
  }

  return <div className="automation-stack">
    <ActionNotice notice={notice} />
    {loadError && <div role="alert">{loadError}</div>}
    {!saved && !loadError && <p role="status">{t("automation.loading")}</p>}
    {saved && <>
      <fieldset className="automation-card" disabled={busy}>
        <legend>{t("automation.push")}</legend>
        <div className="automation-actions">
          <button type="button" className="secondary" onClick={() => void run(async () => {
            const result = await client.importKeywordPushFromChatlog(accountId);
            setConfig(result.config); setSaved(result.config);
            return t("automation.imported");
          })}>{t(hasHook ? "automation.importPushFound" : "automation.importPush")}</button>
          <button type="button" className="secondary" disabled={JSON.stringify(config) !== JSON.stringify(saved)}
            onClick={() => void run(async () => {
              const result = await client.testKeywordPush(accountId);
              await loadLogs();
              if (!result.results.length) throw new Error(t("automation.noPushDestinations"));
              const failed = result.results.filter((item) => !item.ok);
              if (failed.length) return t("automation.pushTestFailed", {
                detail: failed.map((item) => `${pushChannelLabel(item.channel)} (${item.target}): ${item.error ?? t("automation.failure")}`).join("; "),
              });
              return t("automation.pushSubmitted");
            }, true)}>{t("automation.testPush")}</button>
        </div>
        <small className="peer-secondary">{t("automation.pushTestHelp")}</small>
        <Checkbox checked={!config.paused} onChange={(enabled) => change("paused", !enabled)}>{t("automation.enablePush")}</Checkbox>
        <Checkbox checked={config.forwardAll} onChange={(value) => change("forwardAll", value)}>{t("automation.forwardAll")}</Checkbox>
        <label className="automation-field">{t("automation.keywords")}
          <input value={config.keywords} onChange={(event) => change("keywords", event.target.value)} />
        </label>
        <PeerMultiPicker {...peers} label={t("automation.pushContacts")} mode="contacts" disabled={busy}
          value={splitPeerIds(config.forwardContacts)} onChange={(ids) => change("forwardContacts", joinPeerIds(ids))} />
        <PeerMultiPicker {...peers} label={t("automation.pushGroups")} mode="groups" disabled={busy}
          value={splitPeerIds(config.forwardChatrooms)} onChange={(ids) => change("forwardChatrooms", joinPeerIds(ids))} />
        <div className="automation-actions">
          <Checkbox checked={notifyModes.has("native_wechat")} onChange={(enabled) => toggleMode("native_wechat", enabled)}>{t("automation.nativePush")}</Checkbox>
          <Checkbox checked={notifyModes.has("post")} onChange={(enabled) => toggleMode("post", enabled)}>{t("automation.webhook")}</Checkbox>
        </div>
        <PeerMultiPicker {...peers} label={t("automation.pushRecipients")} mode="all" disabled={busy}
          value={splitPeerIds(config.nativeTargets)} onChange={(ids) => change("nativeTargets", joinPeerIds(ids))} />
        <label className="automation-field">{t("automation.webhookUrl")}
          <input type="url" value={config.postUrl} onChange={(event) => change("postUrl", event.target.value)} />
        </label>
        <div className="automation-actions">
          <button type="button" className="continue-button" onClick={() => void run(async () => {
            const result = await client.saveKeywordPushConfig(accountId, config);
            setConfig(result.config); setSaved(result.config);
            return t("automation.saved");
          })}>{t("automation.savePush")}</button>
        </div>
      </fieldset>
      {!!logs.length && <details open>
        <summary>{t("automation.pushLogs", { count: logs.length })}</summary>
        <div className="automation-stack">
          {logs.map((log) => <article className="automation-card" key={log.id}>
            <div className="automation-actions">
              <Badge>{deliveryLabel(log.status)}</Badge> {pushChannelLabel(log.channel)}
              <PeerName id={log.threadId} catalog={peers.catalog} /> →
              {log.channel === "native_wechat" ? <PeerName id={log.target} catalog={peers.catalog} /> : log.target}
            </div>
            <div>{log.matchedKeyword && <strong>{log.matchedKeyword}: </strong>}{log.bodyPreview}</div>
            {log.error && <div>{log.error}</div>}
          </article>)}
        </div>
      </details>}
    </>}
  </div>;
}

function LlmPanel({ client, accountId, llm, hasKey, setLlm, isCurrent }: Context & {
  llm: SummaryLlmConfig; hasKey?: boolean; setLlm: (llm: SummaryLlmConfig) => void;
}) {
  const [baseUrl, setBaseUrl] = useState(llm.baseUrl || "https://api.deepseek.com");
  const [model, setModel] = useState(llm.model || "deepseek-chat");
  const [apiKey, setApiKey] = useState("");
  const [test, setTest] = useState<SummaryLlmTestResult | TestFailure>();
  const { busy, notice, run } = useAction(isCurrent);
  const input = { baseUrl: baseUrl.trim(), model: model.trim(), ...(apiKey.trim() ? { apiKey: apiKey.trim() } : {}) };
  const validBase = (() => {
    try {
      const { protocol, username, password, hash } = new URL(input.baseUrl);
      return (protocol === "http:" || protocol === "https:") && !username && !password && !hash;
    } catch { return false; }
  })();
  const needsKey = llm.apiKeySet && input.baseUrl.replace(/\/+$/, "") !== llm.baseUrl.trim().replace(/\/+$/, "") && !input.apiKey;

  return <fieldset className="automation-card" disabled={busy}>
    <legend>{t("automation.llm")}</legend>
    <ActionNotice notice={notice} />
    <label className="automation-field">{t("automation.apiBaseUrl")}
      <input type="url" value={baseUrl} onChange={(event) => { setBaseUrl(event.target.value); setTest(undefined); }} />
    </label>
    <label className="automation-field">{t("automation.model")}
      <input value={model} onChange={(event) => { setModel(event.target.value); setTest(undefined); }} />
    </label>
    <label className="automation-field">{t(llm.apiKeySet ? "automation.keySet" : "automation.keyUnset")}
      <input type="password" autoComplete="off" value={apiKey}
        onChange={(event) => { setApiKey(event.target.value); setTest(undefined); }} />
    </label>
    {!validBase && <small role="status">{t("automation.invalidBase")}</small>}
    {validBase && needsKey && <small role="status">{t("automation.newProviderKey")}</small>}
    <div className="automation-actions">
      <button type="button" className="secondary" disabled={needsKey || !validBase || !input.model}
        onClick={() => void run(async () => {
          const response = await client.saveSummaryLlmConfig(accountId, input);
          setLlm(response.llm); setApiKey("");
          return t("automation.saved");
        })}>{t("automation.saveModel")}</button>
      <button type="button" className="secondary" disabled={needsKey || !validBase || !input.model}
        onClick={() => void run(async () => {
          setTest(undefined);
          try { setTest(await client.testSummaryLlm(accountId, input)); }
          catch (error) { setTest({ error: errorText(error) }); }
        })}>{t("automation.testModel")}</button>
      <button type="button" className="secondary" onClick={() => void run(async () => {
        const result = await client.importSummaryFromChatlog(accountId);
        if (!result.importedApiKey) throw new Error(t("automation.noChatlogModelKey"));
        const data = await client.getScheduledSummaries(accountId, 1);
        setLlm(data.llm); setBaseUrl(data.llm.baseUrl); setModel(data.llm.model); setApiKey(""); setTest(undefined);
        return t("automation.imported");
      })}>{t(hasKey ? "automation.importModelFound" : "automation.importModel")}</button>
    </div>
    {test && <div className="test-result-box" role="status">
      <Badge tone={"ok" in test && test.ok ? "good" : "bad"}>{t("ok" in test && test.ok ? "automation.success" : "automation.failure")}</Badge>
      {"ok" in test && <>
        <div>{test.latencyMs} ms · {test.model}</div><div>{test.endpoint}</div>
        {test.replyPreview && <div>{test.replyPreview}</div>}
      </>}
      {test.error && <div>{test.error}</div>}
    </div>}
  </fieldset>;
}

function validRecipients(ids: readonly string[]) {
  return ids.length > 0 && ids.length <= 200 && ids.every((id) =>
    !/[\s\x00-\x1f\x7f]/.test(id) && new TextEncoder().encode(id).length <= 256 && id.length > 0,
  );
}

function RecipientsDrawer({ peers, busy, configured, label, onSend, onClose }: {
  peers: PeerOptions; busy: boolean; configured?: string[]; label: string;
  onSend: (ids: string[]) => void; onClose: () => void;
}) {
  const [recipients, setRecipients] = useState(["filehelper"]);
  return <fieldset className="automation-card automation-drawer" disabled={busy}>
    <legend>{label}</legend>
    <PeerMultiPicker {...peers} label={t("automation.testRecipients")} mode="all" value={recipients}
      onChange={setRecipients} disabled={busy} />
    <small className="peer-secondary">{t("automation.testSendHelp")}</small>
    <div className="automation-actions">
      {configured?.length ? <button type="button" className="secondary"
        onClick={() => setRecipients([...new Set(configured)])}>{t("automation.useRuleRecipients")}</button> : null}
      <button type="button" className="continue-button" disabled={!validRecipients(recipients)}
        onClick={() => onSend(recipients)}>{t("automation.confirmTestSend")}</button>
      <button type="button" className="secondary" onClick={onClose}>{t("automation.cancel")}</button>
    </div>
  </fieldset>;
}

function RuleForm({ peers, rule, setRule, busy, save }: {
  peers: PeerOptions; rule: ScheduledSummaryRule; setRule: (rule: ScheduledSummaryRule) => void;
  busy: boolean; save: () => void;
}) {
  const weekdays = t("automation.weekdays").split("|");
  const schedules = { daily: t("automation.daily"), weekly: t("automation.weekly"), interval: t("automation.interval") };
  const validSchedule = rule.schedule === "interval"
    ? Number.isInteger(rule.hours) && rule.hours >= 1 && rule.hours <= 168
    : /^(?:[01]\d|2[0-3]):[0-5]\d$/.test(rule.timeHhmm);
  return <fieldset className="automation-card" disabled={busy}>
    <legend>{t(rule.id ? "automation.editRule" : "automation.newRule")}</legend>
    <label className="automation-field">{t("automation.ruleName")}
      <input value={rule.name} onChange={(event) => setRule({ ...rule, name: event.target.value })} />
    </label>
    <PeerMultiPicker {...peers} label={t("automation.sources")} mode="all" value={rule.sources}
      onChange={(sources) => setRule({ ...rule, sources })} disabled={busy} />
    <PeerMultiPicker {...peers} label={t("automation.recipients")} mode="all" value={rule.recipients}
      onChange={(recipients) => setRule({ ...rule, recipients })} disabled={busy} />
    <div className="automation-actions">
      <label className="automation-field">{t("automation.schedule")}
        <select value={rule.schedule} onChange={(event) => setRule({ ...rule, schedule: event.target.value })}>
          {(["daily", "weekly", "interval"] as const).map((schedule) =>
            <option key={schedule} value={schedule}>{schedules[schedule]}</option>)}
        </select>
      </label>
      {rule.schedule === "weekly" && <label className="automation-field">{t("automation.weekday")}
        <select value={rule.weekday} onChange={(event) => setRule({ ...rule, weekday: Number(event.target.value) })}>
          {weekdays.map((day, index) => <option key={day} value={index}>{day}</option>)}
        </select>
      </label>}
      {rule.schedule === "interval" ? <label className="automation-field">{t("automation.hours")}
        <input type="number" min={1} max={168} step={1} value={rule.hours || ""}
          onChange={(event) => setRule({ ...rule, hours: Number(event.target.value) })} />
      </label> : <label className="automation-field">{t("automation.time", { zone: rule.timezone })}
        <input type="time" value={rule.timeHhmm}
          onChange={(event) => setRule({ ...rule, timeHhmm: event.target.value })} />
      </label>}
    </div>
    <label className="automation-field">{t("automation.focus")}
      <input value={rule.focus} onChange={(event) => setRule({ ...rule, focus: event.target.value })} />
    </label>
    <Checkbox checked={rule.enabled} onChange={(enabled) => setRule({ ...rule, enabled })}>{t("automation.ruleEnabled")}</Checkbox>
    <Checkbox checked={rule.autoSend} onChange={(autoSend) => setRule({ ...rule, autoSend })}>{t("automation.autoSend")}</Checkbox>
    <div className="automation-actions">
      <button type="button" className="continue-button" onClick={save}
        disabled={!rule.name.trim() || !rule.sources.length || !validSchedule || ((rule.autoSend || rule.recipients.length > 0) && !validRecipients(rule.recipients))}>
        {t(rule.id ? "automation.saveRuleChanges" : "automation.addRule")}
      </button>
      {rule.id && <button type="button" className="secondary" onClick={() => setRule(newRule())}>{t("automation.cancelEdit")}</button>}
    </div>
  </fieldset>;
}

function deliveryLabel(status: string) {
  switch (status) {
    case "sent": case "submitted": return t("automation.submitted");
    case "pending": return t("automation.pending");
    case "delivered": return t("automation.delivered");
    case "none": return t("automation.previewOnly");
    case "partial": return t("automation.partial");
    case "failed": return t("automation.failure");
    default: return t("automation.unknownStatus");
  }
}

function deliveryTone(status: string) {
  return status === "sent" || status === "submitted" ? "good" : status === "failed" ? "bad" : status === "partial" ? "warn" : undefined;
}

function stateLabel(state: string) {
  switch (state) {
    case "completed": return t("automation.completed");
    case "failed": return t("automation.failure");
    case "running": return t("automation.running");
    default: return t("automation.unknownStatus");
  }
}

type HistoryFilter = { ruleId: string; deliveryStatus: string; query: string };
const emptyHistory = { ruleId: "", deliveryStatus: "", query: "" };
function historyScope(filters: HistoryFilter): SummaryJobFilters {
  return { ruleId: filters.ruleId || undefined, deliveryStatus: filters.deliveryStatus || undefined };
}

function useHistory(client: ChatlogExtensionsClient, accountId: string, active: boolean, catalog: readonly PeerCandidate[]) {
  const catalogNow = useRef(catalog);
  catalogNow.current = catalog;
  const [recent, setRecent] = useState<ScheduledSummaryJob[]>([]);
  const [results, setResults] = useState<ScheduledSummaryJob[]>([]);
  const [localPool, setLocalPool] = useState<ScheduledSummaryJob[]>([]);
  const [filters, setFilters] = useState<HistoryFilter>(emptyHistory);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [revision, refresh] = useState(0);
  useEffect(() => {
    if (!active) return;
    const controller = new AbortController();
    const signal = controller.signal;
    const scope = historyScope(filters);
    const scoped = !!(scope.ruleId || scope.deliveryStatus);
    const query = filters.query.trim() || undefined;
    setLoading(true);
    setError("");
    const list = (input: SummaryJobFilters & { query?: string }) => client.listSummaryJobs(accountId, { ...input, limit: summaryLimit }, signal);
    const all = list({});
    const main = scoped || query ? list({ ...scope, query }) : all;
    // The server matches stored text and IDs. Also check resolved names and
    // per-delivery errors in the recent records for this rule/status.
    const local = query && scoped ? list(scope) : all;
    // Resolve a small set of friendly names to IDs so that matches outside
    // the newest page can still be found by the server.
    const aliases = query ? catalogNow.current.filter((peer) =>
      matchesPeerQuery(peerSearchFields(peer), query) && !matchesPeerQuery([peer.id], query),
    ).slice(0, 4) : [];
    const named = Promise.all(aliases.map(async (peer) => {
      const result = await list({ ...scope, query: peer.id });
      return result.items.filter((job) => job.deliveries?.some((delivery) => delivery.recipientId === peer.id));
    }));
    void Promise.all([all, main, local, named]).then(([unfiltered, matches, pool, resolved]) => {
      if (signal.aborted) return;
      setRecent(unfiltered.items); setResults(mergeRows(matches.items, resolved.flat())); setLocalPool(pool.items);
    }).catch((err) => { if (!signal.aborted) setError(errorText(err)); })
      .finally(() => { if (!signal.aborted) setLoading(false); });
    return () => controller.abort();
  }, [client, accountId, active, filters, revision]);

  const jobs = useMemo(() => {
    if (!filters.query.trim()) return results;
    const byId = new Map(catalog.map((peer) => [peer.id, peer]));
    const matching = localPool.filter((job) => matchesPeerQuery([
      job.ruleName, job.summaryText, job.error,
      ...(job.deliveries ?? []).flatMap((delivery) => [
        delivery.recipientId, delivery.error, ...peerSearchFields(byId.get(delivery.recipientId)),
      ]),
    ], filters.query));
    return mergeRows(results, matching).sort((a, b) => b.createdAt - a.createdAt).slice(0, summaryLimit);
  }, [catalog, filters.query, localPool, results]);
  return {
    jobs, recent, setRecent, filters, setFilters, loading, error,
    refresh: () => refresh((version) => version + 1),
  };
}

function SummaryPanel({ client, accountId, peers, isCurrent }: Context) {
  const [data, setData] = useState<ScheduledSummariesResponse>();
  const [loadError, setLoadError] = useState("");
  const [tab, setTab] = useState<"rules" | "history">("rules");
  const [rule, setRule] = useState(newRule);
  const ruleEditor = useRef<HTMLDivElement>(null);
  const [testRule, setTestRule] = useState<string>();
  const [testJob, setTestJob] = useState<string>();
  const [openedJob, setOpenedJob] = useState<string>();
  const [confirmClear, setConfirmClear] = useState(false);
  const [query, setQuery] = useState("");
  const { busy, notice, run } = useAction(isCurrent);
  const history = useHistory(client, accountId, tab === "history", peers.catalog);

  useEffect(() => {
    const controller = new AbortController();
    void client.getScheduledSummaries(accountId, summaryLimit, controller.signal).then((result) => {
      if (!controller.signal.aborted) { setData(result); history.setRecent(result.jobs); }
    }).catch((error) => { if (!controller.signal.aborted) setLoadError(errorText(error)); });
    return () => controller.abort();
  }, [client, accountId, history.setRecent]);

  if (!data) return loadError ? <div role="alert">{loadError}</div> : <p role="status">{t("automation.loading")}</p>;
  const rules = data.rules;
  const labels = (ids: string[]) => ids.map((id) => resolvePeerLabel(id, peers.catalog)).join(", ") || "—";
  const byId = new Map(rules.map((item) => [item.id, item]));
  const configuredRecipients = (job: ScheduledSummaryJob) => byId.get(job.ruleId)?.recipients ?? [];

  function saveRule(item: ScheduledSummaryRule, reset = false) {
    void run(async () => {
      const result = await client.upsertSummaryRule(accountId, item);
      setData((previous) => previous && { ...previous, rules: mergeRows(previous.rules, [result.rule]) });
      if (reset) setRule(newRule());
      else setRule((draft) => draft.id === item.id ? { ...draft, enabled: result.rule.enabled } : draft);
      return t("automation.saved");
    });
  }

  function setHistoryFilter(filters: HistoryFilter) {
    setConfirmClear(false);
    history.setFilters(filters);
    history.refresh();
  }

  function showResult(job: ScheduledSummaryJob, resetFilters: boolean) {
    setOpenedJob(job.id);
    setTab("history");
    setTestRule(undefined); setTestJob(undefined);
    if (resetFilters) { setQuery(""); setHistoryFilter(emptyHistory); }
    else history.refresh();
    return t("automation.jobResult", { name: job.ruleName, status: job.state === "completed" ? deliveryLabel(job.deliveryStatus) : stateLabel(job.state) });
  }

  function runRule(item: ScheduledSummaryRule, recipients?: string[]) {
    if (recipients && !validRecipients(recipients)) return;
    void run(async () => {
      if (recipients) setTestRule(undefined);
      const result = await client.runSummaryRule(accountId, item.id, recipients
        ? { preview: false, sendNow: true, recipients, isTest: true }
        : { preview: true, sendNow: false });
      return showResult(result.job, true);
    }, !!recipients);
  }

  function sendJob(job: ScheduledSummaryJob, recipients?: string[]) {
    if (!validRecipients(recipients ?? configuredRecipients(job))) return;
    void run(async () => {
      setTestJob(undefined);
      const result = await client.sendSummaryJob(accountId, job.id, recipients
        ? { recipients, isTest: true } : { isTest: false });
      return showResult(result.job, true);
    }, true);
  }

  const hasRuleFilter = !!(history.filters.ruleId || history.filters.deliveryStatus);
  const historyCount = history.recent.length >= summaryLimit ? `${summaryLimit}+` : String(history.recent.length);
  return <div className="automation-stack">
    <div className="automation-actions" role="group" aria-label={t("automation.summary")}>
      <button type="button" aria-pressed={tab === "rules"} className={tab === "rules" ? "continue-button" : "secondary"}
        onClick={() => setTab("rules")}>{t("automation.rulesTab")}</button>
      <button type="button" aria-pressed={tab === "history"} className={tab === "history" ? "continue-button" : "secondary"}
        onClick={() => setTab("history")}>{t("automation.historyTab", { total: historyCount })}</button>
    </div>
    <ActionNotice notice={notice} />
    <div hidden={tab !== "rules"}>
      <div className="automation-stack">
        <LlmPanel client={client} accountId={accountId} peers={peers} isCurrent={isCurrent} llm={data.llm}
          hasKey={data.chatlogHasDeepseekKey} setLlm={(llm) => setData((previous) => previous && { ...previous, llm })} />
        <div ref={ruleEditor}>
          <RuleForm peers={peers} rule={rule} setRule={setRule} busy={busy}
            save={() => saveRule({ ...rule, name: rule.name.trim(), focus: rule.focus.trim() }, true)} />
        </div>
        {rules.length > 0 && <section className="automation-stack">
          <h3>{t("automation.ruleList", { count: rules.length })}</h3>
          {rules.map((item) => <article className="automation-card" key={item.id}>
            <div className="automation-actions">
              <strong>{item.name}</strong><Badge>{t(item.enabled ? "automation.enabled" : "automation.paused")}</Badge>
              <Badge>{t(item.autoSend ? "automation.autoSendBadge" : "automation.previewOnly")}</Badge>
            </div>
            <div className="peer-secondary">{item.schedule === "interval"
              ? t("automation.intervalValue", { hours: item.hours })
              : `${item.schedule === "weekly" ? t("automation.weekdays").split("|")[item.weekday] ?? "" : t("automation.daily")} ${item.timeHhmm} (${item.timezone})`}</div>
            <div>{t("automation.sources")}: {labels(item.sources)}</div>
            <div>{t("automation.recipients")}: {labels(item.recipients)}</div>
            <div className="automation-actions">
              <button type="button" className="secondary" disabled={busy} onClick={() => runRule(item)}>{t("automation.previewNow")}</button>
              <button type="button" className="secondary" disabled={busy} aria-expanded={testRule === item.id}
                onClick={() => setTestRule(testRule === item.id ? undefined : item.id)}>{t("automation.testSend")}</button>
              <button type="button" className="secondary" disabled={busy} onClick={() => {
                setRule(item); ruleEditor.current?.scrollIntoView({ block: "nearest" });
                ruleEditor.current?.querySelector("input")?.focus({ preventScroll: true });
              }}>{t("automation.edit")}</button>
              <button type="button" className="secondary" disabled={busy}
                onClick={() => saveRule({ ...item, enabled: !item.enabled })}>{t(item.enabled ? "automation.pause" : "automation.enable")}</button>
              <button type="button" className="secondary" disabled={busy} onClick={() => void run(async () => {
                await client.deleteSummaryRule(accountId, item.id);
                setData((previous) => previous && { ...previous, rules: previous.rules.filter((entry) => entry.id !== item.id) });
                if (rule.id === item.id) setRule(newRule());
                return t("automation.deleted");
              })}>{t("automation.delete")}</button>
            </div>
            {testRule === item.id && <RecipientsDrawer peers={peers} busy={busy} configured={item.recipients}
              label={t("automation.testSend")} onClose={() => setTestRule(undefined)} onSend={(ids) => runRule(item, ids)} />}
          </article>)}
        </section>}
      </div>
    </div>
    {tab === "history" && <section className="automation-stack">
      <form className="history-toolbar" onSubmit={(event) => { event.preventDefault(); setHistoryFilter({ ...history.filters, query: query.trim() }); }}>
        <label className="automation-field">{t("automation.filterRule")}
          <select value={history.filters.ruleId} disabled={busy}
            onChange={(event) => setHistoryFilter({ ...history.filters, ruleId: event.target.value })}>
            <option value="">{t("automation.allRules")}</option>
            {rules.map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}
          </select>
        </label>
        <label className="automation-field">{t("automation.filterStatus")}
          <select value={history.filters.deliveryStatus} disabled={busy}
            onChange={(event) => setHistoryFilter({ ...history.filters, deliveryStatus: event.target.value })}>
            <option value="">{t("automation.allStatuses")}</option>
            {historyStatuses.map((status) => <option key={status} value={status}>
              {status === "failed" ? t("automation.sendFailed") : status === "sent" ? t("automation.sentFilter") : deliveryLabel(status)}
            </option>)}
          </select>
        </label>
        <label className="automation-field history-search">{t("automation.searchHistory")}
          <input type="search" value={query} disabled={busy}
            onChange={(event) => { setQuery(event.target.value); setConfirmClear(false); }}
            placeholder={t("automation.searchHistoryHint")} />
        </label>
        <button type="submit" className="secondary" disabled={busy}>{t("automation.refreshHistory")}</button>
        <button type="button" className="secondary" disabled={busy || history.loading || !!(query.trim() || history.filters.query)}
          onClick={() => setConfirmClear(!confirmClear)} aria-expanded={confirmClear}>{t("automation.clearHistory")}</button>
      </form>
      {(query.trim() || history.filters.query) && <small className="peer-secondary">{t("automation.clearWithoutQuery")}</small>}
      {confirmClear && <div className="test-result-box">
        <div>{t(hasRuleFilter ? "automation.clearFilteredConfirm" : "automation.clearAllConfirm")}</div>
        <div className="automation-actions">
          <button type="button" className="secondary" disabled={busy} onClick={() => setConfirmClear(false)}>{t("automation.cancel")}</button>
          <button type="button" className="continue-button" disabled={busy} onClick={() => void run(async () => {
            const result = await client.clearSummaryJobs(accountId, historyScope(history.filters));
            setConfirmClear(false); history.refresh();
            return t("automation.cleared", { count: result.deletedCount });
          })}>{t("automation.confirmClear")}</button>
        </div>
      </div>}
      {history.loading ? <p role="status">{t("automation.loading")}</p> : history.error ? <p role="alert">{history.error}</p>
        : !history.jobs.length ? <p>{t("automation.noHistory")}</p> : history.jobs.map((job) => {
          const recipients = configuredRecipients(job);
          const completed = job.state === "completed" && !!job.summaryText;
          const attempts = job.deliveries ?? [];
          return <article className="automation-card" key={job.id}>
            <div className="automation-actions">
              <strong>{job.ruleName}</strong>
              <Badge tone={job.state === "failed" ? "bad" : undefined}>{stateLabel(job.state)}</Badge>
              <Badge tone={deliveryTone(job.deliveryStatus)}>{deliveryLabel(job.deliveryStatus)}</Badge>
            </div>
            <div className="peer-secondary">{time(job.createdAt)} · {t("automation.messageCount", { count: job.messageCount })}</div>
            <div className="peer-secondary">{time(job.windowStart)} – {time(job.windowEnd)}</div>
            {job.error && <div>{job.error}</div>}
            {attempts.length > 0 && <div className="automation-stack">
              <strong>{t("automation.deliveries")}</strong>
              <ul className="automation-deliveries">{attempts.map((delivery) => <li key={delivery.id}>
                <div className="automation-actions">
                  <PeerName id={delivery.recipientId} catalog={peers.catalog} />
                  {delivery.isTest && <Badge>{t("automation.testBadge")}</Badge>}
                  <Badge tone={deliveryTone(delivery.status)}>{deliveryLabel(delivery.status)}</Badge>
                  <time className="peer-secondary">{time(delivery.sentAt)}</time>
                </div>
                {delivery.error && <div>{delivery.error}</div>}
              </li>)}</ul>
            </div>}
            {job.summaryText && <details open={openedJob === job.id ? true : undefined}>
              <summary>{t("automation.summaryText")}</summary>
              <pre>{job.summaryText}</pre>
              <CopyButton value={job.summaryText}>{t("automation.copySummary")}</CopyButton>
            </details>}
            {completed && <small className="peer-secondary">{validRecipients(recipients)
              ? t("automation.ruleRecipients", { names: labels(recipients) }) : t("automation.noRuleRecipients")}</small>}
            <div className="automation-actions">
              {completed && <>
                <button type="button" className="secondary" disabled={busy || !validRecipients(recipients)}
                  onClick={() => sendJob(job)}>
                  {t(attempts.length || job.deliveryStatus !== "none" ? "automation.resend" : "automation.send")}
                </button>
                <button type="button" className="secondary" disabled={busy} aria-expanded={testJob === job.id}
                  onClick={() => setTestJob(testJob === job.id ? undefined : job.id)}>{t("automation.sendToOther")}</button>
              </>}
              <button type="button" className="secondary" disabled={busy} onClick={() => void run(async () => {
                await client.deleteSummaryJob(accountId, job.id);
                history.refresh();
                return t("automation.deleted");
              })}>{t("automation.delete")}</button>
            </div>
            {completed && testJob === job.id && <RecipientsDrawer peers={peers} busy={busy}
              label={t("automation.sendToOther")} onClose={() => setTestJob(undefined)} onSend={(ids) => sendJob(job, ids)} />}
          </article>;
        })}
    </section>}
  </div>;
}
