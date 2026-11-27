import React, { useCallback, useEffect, useRef, useState } from "react";
import {
  ChatlogExtensionsClient,
  type ChatlogConfigDiscovery,
  type WcdbMessageCategoryStats,
  type WcdbSyncStatus,
} from "@agent-wechat/shared";
import { formatLocale, t } from "./i18n.ts";
import type { HubSession } from "./session.ts";
import { WcdbLegendBar } from "./wcdb-diff-helpers.tsx";
import "./wcdb-diff.css";

const basename = (path: string) => path.split("/").filter(Boolean).pop() ?? path;

export function WcdbSyncPanel({
  client,
  accountId,
  session,
}: {
  client: ChatlogExtensionsClient;
  accountId: string;
  session?: HubSession;
}) {
  const [status, setStatus] = useState<WcdbSyncStatus | null>(null);
  const [dirs, setDirs] = useState<string[]>([]);
  const [chatlogConfig, setChatlogConfig] = useState<ChatlogConfigDiscovery | null>(null);
  const [nativeDataDir, setNativeDataDir] = useState("");
  const [keysFile, setKeysFile] = useState("");
  const [enabled, setEnabled] = useState(true);
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState("");
  const statusRequest = useRef<AbortController | null>(null);

  const refreshStatusOnly = useCallback(async () => {
    if (statusRequest.current) return;
    const request = new AbortController();
    statusRequest.current = request;
    try {
      const next = await client.getWcdbSyncStatus(accountId, request.signal);
      if (!request.signal.aborted) setStatus(next);
    } catch {
      // Keep the last status and any form notice on a background refresh failure.
    } finally {
      if (statusRequest.current === request) statusRequest.current = null;
    }
  }, [client, accountId]);

  async function refresh() {
    try {
      const [st, discovered] = await Promise.all([
        client.getWcdbSyncStatus(accountId),
        client.discoverMacosWcdbDirs(accountId),
      ]);
      setStatus(st);
      setDirs(discovered.dataDirs);
      setChatlogConfig(discovered.chatlogConfig ?? null);
      setNativeDataDir(
        st.nativeDataDir ??
          discovered.chatlogConfig?.accounts[0]?.dataDir ??
          discovered.dataDirs[0] ??
          "",
      );
      setKeysFile(
        st.keysFile ?? discovered.chatlogConfig?.accounts[0]?.keysFile ?? "",
      );
      setEnabled(st.enabled);
    } catch (err) {
      setNotice(err instanceof Error ? err.message : String(err));
    }
  }

  async function handleImportChatlog(chatlogAccount?: string) {
    setBusy(true);
    setNotice("");
    try {
      const res = await client.importFromLocalChatlog(accountId, {
        chatlogAccount,
        syncNow: true,
      });
      setStatus(res.status);
      if (res.status.nativeDataDir) setNativeDataDir(res.status.nativeDataDir);
      if (res.status.keysFile) setKeysFile(res.status.keysFile);
      setEnabled(res.status.enabled);
      const syncInfo = res.syncResult
        ? `，已增量同步 ${res.syncResult.messagesSynced} 条消息`
        : "";
      setNotice(`已复用本机 chatlog 配置并开启实时同步${syncInfo}`);
    } catch (err) {
      setNotice(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  }

  useEffect(() => {
    void refresh();
    return () => {
      statusRequest.current?.abort();
      statusRequest.current = null;
    };
  }, [client, accountId]);

  useEffect(() => {
    return session?.onEvent((event, eventAccount) => {
      if (
        eventAccount === accountId &&
        (event.kind === "wcdb.synced" ||
          event.kind === "message.committed" ||
          event.kind === "message.recalled")
      ) {
        void refreshStatusOnly();
      }
    });
  }, [session, accountId, refreshStatusOnly]);

  async function handleSave(e: React.FormEvent) {
    e.preventDefault();
    setBusy(true);
    setNotice("");
    try {
      const next = await client.configureWcdbSync(accountId, {
        enabled,
        nativeDataDir: nativeDataDir.trim(),
        keysFile: keysFile.trim(),
        pollIntervalMs: status?.pollIntervalMs || 1000,
      });
      setStatus(next);
      setNotice("已保存 macOS WCDB 4.x 实时同步配置");
    } catch (err) {
      setNotice(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  }

  async function handleExtractKeys() {
    if (!nativeDataDir.trim()) {
      setNotice("请先选择或填写 macOS 微信数据目录");
      return;
    }
    setBusy(true);
    setNotice("正在通过 Frida Hook CCKeyDerivationPBKDF 提取密钥，请在重启后的微信中完成登录…");
    try {
      const res = await client.extractMacosWcdbKeys(accountId, {
        nativeDataDir: nativeDataDir.trim(),
        timeoutSeconds: 60,
      });
      setKeysFile(res.keysFile);
      setNotice(`密钥提取完成，已校验 ${res.verifiedDatabases} 个 WCDB 数据库`);
    } catch (err) {
      setNotice(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  }

  async function handleSyncNow() {
    setBusy(true);
    setNotice("");
    try {
      const res = await client.runWcdbSyncNow(accountId);
      await refresh();
      setNotice(
        `同步完成：扫描 ${res.shardsScanned} 个分片（跳过未变更 ${res.shardsSkippedUnchanged} 个），新增/更新 ${res.messagesSynced} 条消息，索引 ${res.mentionsIndexed} 条被 @ 记录`,
      );
    } catch (err) {
      setNotice(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  }

  const stats: WcdbMessageCategoryStats = status?.categoryStats ?? {
    total: status?.syncedMessages ?? 0,
    group: 0,
    direct: 0,
    officialAccount: 0,
    serviceAccount: 0,
    filehelper: 0,
    other: 0,
  };
  const categories = [
    ["group", t("wcdbSync.group")],
    ["direct", t("wcdbSync.direct")],
    ["officialAccount", t("wcdbSync.officialAccount")],
    ["serviceAccount", t("wcdbSync.serviceAccount")],
    ["filehelper", t("wcdbSync.filehelper")],
    ["other", t("wcdbSync.other")],
  ] as const;
  const visibleCategories = categories.filter(([key]) => key !== "other" || stats.other > 0);
  const locale = formatLocale();
  const share = new Intl.NumberFormat(locale, { style: "percent", maximumFractionDigits: 2 });
  const agentTotal = typeof status?.agentTotalMessages === "number" ? status.agentTotalMessages : null;
  const nativeTotal = typeof status?.nativeTotalMessages === "number" ? status.nativeTotalMessages : null;
  const syncRate = typeof status?.syncRate === "number" ? Math.max(0, Math.min(1, status.syncRate)) : null;
  const diffCount = agentTotal !== null && nativeTotal !== null ? Math.abs(agentTotal - nativeTotal) : null;
  const isCaughtUp = syncRate !== null && diffCount === 0;
  const syncRateLabel = syncRate === null
    ? "—"
    : syncRate >= 1
      ? share.format(1)
      : new Intl.NumberFormat(locale, {
        style: "percent",
        minimumFractionDigits: 1,
        maximumFractionDigits: 2,
      }).format(syncRate);
  const syncRateDetail = agentTotal !== null && nativeTotal !== null && diffCount === 0
    ? t("wcdbSync.syncRateMatched", {
      agent: agentTotal.toLocaleString(locale),
      native: nativeTotal.toLocaleString(locale),
    })
    : agentTotal !== null && nativeTotal !== null && diffCount !== null && diffCount > 0
      ? t("wcdbSync.syncRateDiff", {
        agent: agentTotal.toLocaleString(locale),
        native: nativeTotal.toLocaleString(locale),
        diff: diffCount.toLocaleString(locale),
      })
      : t("wcdbSync.syncRateUnavailable");
  const lastSync = status?.lastSyncAt;
  const lastSyncTime = lastSync && Number.isFinite(Date.parse(lastSync))
    ? new Date(lastSync).toLocaleTimeString(locale)
    : lastSync;
  const [state, stateLabel] = status?.running
    ? ["running", t("wcdbSync.running")]
    : status?.configured
      ? ["paused", t("wcdbSync.paused")]
      : ["unconfigured", t("wcdbSync.unconfigured")];

  return (
    <section className="wcdb-panel">
      <div className="wcdb-header-strip">
        <div className="wcdb-panel-row">
          <span className="wcdb-state" data-state={state}>{stateLabel}</span>
          {lastSync && (
            <time className="wcdb-last-sync" dateTime={lastSync}>
              {t("wcdbSync.lastSync", { time: lastSyncTime })}
            </time>
          )}
          {status?.lastError && (
            <span className="wcdb-error-badge" title={status.lastError}>
              {t("wcdbSync.lastError", { error: status.lastError })}
            </span>
          )}
        </div>
        <button
          type="button"
          className="wcdb-button wcdb-button-primary"
          onClick={handleSyncNow}
          disabled={busy || !status?.configured}
        >
          {t("wcdbSync.syncNow")}
        </button>
      </div>

      {status && (
        <div className="wcdb-hero-card">
          <div className="wcdb-hero-top">
            <div className="wcdb-total">
              <span>{t("wcdbSync.total")}</span>
              <strong>{stats.total.toLocaleString(locale)}</strong>
            </div>
            <div className="wcdb-panel-row">
              <span className="wcdb-diff-chip native-only">
                {t("wcdbSync.nativeOnly")} {status.nativeOnlyCount.toLocaleString(locale)}
              </span>
              <span className="wcdb-diff-chip agent-only">
                {t("wcdbSync.agentOnly")} {status.agentOnlyCount.toLocaleString(locale)}
              </span>
              <span className="wcdb-diff-chip content-diff">
                {t("wcdbSync.contentDiff")} {status.contentDiffCount.toLocaleString(locale)}
              </span>
            </div>
          </div>
          <div
            className="wcdb-sync-rate"
            data-complete={isCaughtUp ? "true" : "false"}
            data-unavailable={syncRate === null ? "true" : "false"}
          >
            <div className="wcdb-sync-rate-head">
              <div className="wcdb-sync-rate-copy">
                <strong>{t("wcdbSync.syncRate")}</strong>
                <span>{syncRateDetail}</span>
              </div>
              <strong className="wcdb-sync-rate-value" data-complete={isCaughtUp ? "true" : "false"}>
                {syncRateLabel}
              </strong>
            </div>
            <div className="wcdb-sync-rate-track" aria-hidden="true">
              <div className="wcdb-sync-rate-fill" style={{ width: `${syncRate !== null ? syncRate * 100 : 0}%` }} />
            </div>
          </div>
          <div className="wcdb-category-bar" aria-hidden="true">
            {visibleCategories.filter(([key]) => stats[key] > 0 && stats.total > 0).map(([key]) => (
              <span
                key={key}
                data-category={key}
                style={{ width: `${(stats[key] / stats.total) * 100}%` }}
              />
            ))}
          </div>
          <dl className="wcdb-category-grid">
            {visibleCategories.map(([key, label]) => (
              <div key={key} data-category={key}>
                <dt>{label}</dt>
                <dd>
                  <strong>{stats[key].toLocaleString(locale)}</strong>
                  <span>{share.format(stats.total > 0 ? stats[key] / stats.total : 0)}</span>
                </dd>
              </div>
            ))}
          </dl>
        </div>
      )}

      <div className="wcdb-legend-compact">
        <WcdbLegendBar />
      </div>

      <details className="wcdb-config-drawer" open={!status?.configured}>
        <summary>
          <strong>{t("wcdbSync.configure")}</strong>
          {status?.configured && status.nativeDataDir && (
            <span className="wcdb-config-hint" title={status.nativeDataDir}>
              {basename(status.nativeDataDir)}
            </span>
          )}
        </summary>
        <form onSubmit={handleSave} className="wcdb-config-form">
          {chatlogConfig?.found && (
            <div className="wcdb-chatlog-card">
              <div className="wcdb-panel-row">
                <strong>{t("wcdbSync.chatlogFound")}</strong>
                <button
                  className="wcdb-button wcdb-button-soft"
                  type="button"
                  onClick={() => void handleImportChatlog()}
                  disabled={busy}
                >
                  {t("wcdbSync.importDefault")}
                </button>
              </div>
              {chatlogConfig.configPath && <code>{chatlogConfig.configPath}</code>}
              {chatlogConfig.accounts.length > 0 && (
                <div className="wcdb-panel-row">
                  {chatlogConfig.accounts.map((acc) => (
                    <button
                      key={`${acc.account}:${acc.dataDir}`}
                      className="wcdb-button wcdb-button-chip"
                      type="button"
                      disabled={busy}
                      onClick={() => void handleImportChatlog(acc.account || undefined)}
                    >
                      {t("wcdbSync.importAccount", { account: acc.account || basename(acc.dataDir) })}
                      {acc.keysFile ? " (all_keys.json)" : acc.hasDataKey ? " (data_key)" : ""}
                    </button>
                  ))}
                </div>
              )}
            </div>
          )}

          <label className="wcdb-field">
            <span>{t("wcdbSync.dataDir")}</span>
            <input
              type="text"
              value={nativeDataDir}
              onChange={(e) => setNativeDataDir(e.target.value)}
              placeholder="~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/..."
            />
          </label>
          {dirs.length > 0 && (
            <div className="wcdb-panel-row">
              <span>{t("wcdbSync.discoveredDirs")}</span>
              {dirs.map((dir) => (
                <button
                  key={dir}
                  className="wcdb-button wcdb-button-chip"
                  type="button"
                  title={dir}
                  aria-pressed={nativeDataDir === dir}
                  disabled={busy}
                  onClick={() => setNativeDataDir(dir)}
                >
                  {basename(dir)}
                </button>
              ))}
            </div>
          )}

          <label className="wcdb-field">
            <span>{t("wcdbSync.keysFile")}</span>
            <input
              type="text"
              value={keysFile}
              onChange={(e) => setKeysFile(e.target.value)}
              placeholder="/path/to/all_keys.json"
            />
          </label>

          <div className="wcdb-panel-row wcdb-config-options">
            <label className="wcdb-toggle">
              <input
                type="checkbox"
                checked={enabled}
                onChange={(e) => setEnabled(e.target.checked)}
              />
              {t("wcdbSync.backgroundSync")}
            </label>
          </div>

          <div className="wcdb-panel-row">
            <button type="submit" className="wcdb-button wcdb-button-primary" disabled={busy}>
              {t("wcdbSync.save")}
            </button>
            <button type="button" className="wcdb-button wcdb-button-secondary" onClick={handleExtractKeys} disabled={busy}>
              {t("wcdbSync.extractKeys")}
            </button>
          </div>
        </form>
      </details>

      {notice && <p className="wcdb-notice" role="status">{notice}</p>}
    </section>
  );
}
