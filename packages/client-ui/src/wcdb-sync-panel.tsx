import React, { useCallback, useEffect, useId, useRef, useState } from "react";
import {
  ChatlogExtensionsClient,
  type ChatlogConfigDiscovery,
  type WcdbKeyReadiness,
  type WcdbMessageCategoryStats,
  type WcdbSyncStatus,
} from "@agent-wechat/shared";
import { formatLocale, t } from "./i18n.ts";
import type { HubSession } from "./session.ts";
import { WcdbLegendBar } from "./wcdb-diff-helpers.tsx";
import { parseWcdbXorKey, wcdbReadinessSteps } from "./wcdb-key-readiness.ts";
import "./wcdb-diff.css";

const basename = (path: string) => path.split("/").filter(Boolean).pop() ?? path;

type Props = {
  client: ChatlogExtensionsClient;
  accountId: string;
  session?: HubSession;
};

export function WcdbSyncPanel(props: Props) {
  return <AccountWcdbSyncPanel key={props.accountId} {...props} />;
}

function AccountWcdbSyncPanel({ client, accountId, session }: Props) {
  const guideId = useId();
  const [status, setStatus] = useState<WcdbSyncStatus | null>(null);
  const [readiness, setReadiness] = useState<WcdbKeyReadiness | null>(null);
  const [platform, setPlatform] = useState("");
  const [checking, setChecking] = useState(true);
  const [checkFailed, setCheckFailed] = useState(false);
  const [dirs, setDirs] = useState<string[]>([]);
  const [chatlogConfig, setChatlogConfig] = useState<ChatlogConfigDiscovery | null>(null);
  const [nativeDataDir, setNativeDataDir] = useState("");
  const [keysFile, setKeysFile] = useState("");
  const [enabled, setEnabled] = useState(true);
  const [busy, setBusy] = useState<"sync" | "config" | "import" | "extract" | "image" | null>(null);
  const [notice, setNotice] = useState("");
  const [imageFeedback, setImageFeedback] = useState<
    "invalid-length" | "invalid-xor" | "failed" | { savedFor: string } | null
  >(null);
  const lifetime = useRef<AbortController | null>(null);
  const refreshRequest = useRef<{ controller: AbortController; checksKeys: boolean } | null>(null);
  const configDrawer = useRef<HTMLDetailsElement>(null);
  const imageInput = useRef<HTMLInputElement>(null);
  const xorInput = useRef<HTMLInputElement>(null);

  const refresh = useCallback(async ({
    discover = false,
    checkKeys = true,
    replace = false,
  } = {}) => {
    const current = refreshRequest.current;
    if (current && !replace && (current.checksKeys || !checkKeys)) return;
    current?.controller.abort();
    const controller = new AbortController();
    const { signal } = controller;
    const request = { controller, checksKeys: checkKeys };
    refreshRequest.current = request;
    if (checkKeys) setChecking(true);
    try {
      const sync = client.getWcdbSyncStatus(accountId, signal);
      const discovery = discover ? client.discoverMacosWcdbDirs(accountId, signal) : undefined;
      // Reading sync status can import chatlog configuration. Check keys after
      // that read settles so the scan sees the newly selected profile.
      const keys = checkKeys
        ? sync.catch(() => {}).then(() => signal.aborted
          ? undefined
          : client.getWcdbKeyReadiness(accountId, undefined, signal))
        : undefined;
      const [st, found, result] = await Promise.allSettled([sync, discovery, keys]);
      if (signal.aborted) return;
      if (st.status === "fulfilled") setStatus(st.value);
      if (found.status === "fulfilled" && found.value) {
        const discovered = found.value;
        const initial = st.status === "fulfilled" ? st.value : null;
        setPlatform(discovered.platform);
        setDirs(discovered.dataDirs);
        setChatlogConfig(discovered.chatlogConfig ?? null);
        setNativeDataDir(initial?.nativeDataDir ??
          discovered.chatlogConfig?.accounts[0]?.dataDir ?? discovered.dataDirs[0] ?? "");
        setKeysFile(initial?.keysFile ?? discovered.chatlogConfig?.accounts[0]?.keysFile ?? "");
      } else if (discover && st.status === "fulfilled") {
        setNativeDataDir(st.value.nativeDataDir ?? "");
        setKeysFile(st.value.keysFile ?? "");
      }
      if (discover && st.status === "fulfilled") setEnabled(st.value.enabled);
      if (result.status === "fulfilled" && result.value) setReadiness(result.value);
      if (checkKeys) setCheckFailed(st.status === "rejected" || result.status === "rejected");
    } finally {
      if (refreshRequest.current === request) {
        refreshRequest.current = null;
        if (checkKeys) setChecking(false);
      }
    }
  }, [client, accountId]);

  useEffect(() => {
    const controller = new AbortController();
    lifetime.current = controller;
    void refresh({ discover: true });
    return () => {
      controller.abort();
      lifetime.current = null;
      refreshRequest.current?.controller.abort();
      refreshRequest.current = null;
      if (imageInput.current) imageInput.current.value = "";
      if (xorInput.current) xorInput.current.value = "";
    };
  }, [refresh]);

  useEffect(() => {
    return session?.onEvent((event, eventAccount) => {
      if (eventAccount !== accountId) return;
      if (event.kind === "wcdb.synced") void refresh();
      else if (event.kind === "message.committed" || event.kind === "message.recalled") {
        void refresh({ checkKeys: false });
      }
    });
  }, [session, accountId, refresh]);

  async function runAction(
    kind: NonNullable<typeof busy>,
    action: (signal: AbortSignal) => Promise<void>,
  ) {
    const signal = lifetime.current?.signal;
    if (!signal || signal.aborted || busy) return;
    setBusy(kind);
    if (kind === "image") setImageFeedback(null);
    else setNotice("");
    try {
      await action(signal);
    } catch {
      // Do not put response bodies (which could be supplied by a remote hub) in the form.
      if (!signal.aborted) {
        if (kind === "image") setImageFeedback("failed");
        else setNotice(t("wcdbSync.actionFailed"));
      }
    } finally {
      if (!signal.aborted) setBusy(null);
    }
  }

  function handleImportChatlog(chatlogAccount?: string) {
    return runAction("import", async (signal) => {
      const res = await client.importFromLocalChatlog(accountId, {
        chatlogAccount,
        syncNow: true,
      }, signal);
      if (signal.aborted) return;
      setStatus(res.status);
      if (res.status.nativeDataDir) setNativeDataDir(res.status.nativeDataDir);
      if (res.status.keysFile) setKeysFile(res.status.keysFile);
      setEnabled(res.status.enabled);
      setNotice(res.syncResult
        ? t("wcdbSync.importedAndSynced", { messages: res.syncResult.messagesSynced })
        : t("wcdbSync.imported"));
      await refresh({ replace: true });
    });
  }

  function handleSave(e: React.FormEvent) {
    e.preventDefault();
    return runAction("config", async (signal) => {
      const next = await client.configureWcdbSync(accountId, {
        enabled,
        nativeDataDir: nativeDataDir.trim(),
        keysFile: keysFile.trim(),
        pollIntervalMs: status?.pollIntervalMs || 1000,
      }, signal);
      if (signal.aborted) return;
      setStatus(next);
      setNotice(t("wcdbSync.savedSettings"));
      await refresh({ replace: true });
    });
  }

  function handleExtractKeys() {
    if (!nativeDataDir.trim()) {
      setNotice(t("wcdbSync.chooseDataDir"));
      return;
    }
    return runAction("extract", async (signal) => {
      setNotice(t("wcdbSync.extractingKeys"));
      const res = await client.extractMacosWcdbKeys(accountId, {
        nativeDataDir: nativeDataDir.trim(),
        timeoutSeconds: 60,
      }, signal);
      if (signal.aborted) return;
      setKeysFile(res.keysFile);
      setNotice(t("wcdbSync.extractedKeys", { databases: res.verifiedDatabases }));
    });
  }

  function handleSyncNow() {
    return runAction("sync", async (signal) => {
      const res = await client.runWcdbSyncNow(accountId, signal);
      if (signal.aborted) return;
      setNotice(t("wcdbSync.syncFinished", {
        scanned: res.shardsScanned, skipped: res.shardsSkippedUnchanged,
        messages: res.messagesSynced, mentions: res.mentionsIndexed,
      }));
      await refresh({ replace: true });
    });
  }

  function handleSaveImageKey(e: React.FormEvent) {
    e.preventDefault();
    if (busy || !imageInput.current || !readiness?.dataDir) return;
    const imgKey = imageInput.current.value.trim();
    const length = new TextEncoder().encode(imgKey).length;
    if (length < 16 || length > 128) {
      setImageFeedback("invalid-length");
      return;
    }
    const xorKey = parseWcdbXorKey(xorInput.current?.value ?? "");
    if (xorKey === null) {
      setImageFeedback("invalid-xor");
      return;
    }
    // Keep the secret out of React state and clear the form before submitting.
    imageInput.current.value = "";
    if (xorInput.current) xorInput.current.value = "";
    const selectedDir = readiness.dataDir;
    return runAction("image", async (signal) => {
      const next = await client.saveWcdbImageKey(accountId, {
        imgKey, xorKey, nativeDataDir: selectedDir,
      }, signal);
      if (signal.aborted) return;
      setReadiness(next);
      setImageFeedback({ savedFor: selectedDir });
      await refresh({ replace: true });
    });
  }

  function openConfig() {
    const drawer = configDrawer.current;
    if (!drawer) return;
    drawer.open = true;
    drawer.querySelector("summary")?.focus();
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

  const steps = wcdbReadinessSteps(readiness, status);
  const stepLabels = [
    t("wcdbSync.stepDataDir"), t("wcdbSync.stepDatabase"),
    t("wcdbSync.stepImage"), t("wcdbSync.stepSync"),
  ];
  const db = readiness?.databaseKey;
  const image = readiness?.imageKey;
  const dbState = !db ? "unknown" : steps[1] === "done" ? "ready" : db.present ? "partial" : "missing";
  const imageState = !image ? "unknown" : !image.present ? "missing" : image.verified ? "ready"
    : image.templateAvailable ? "unverified" : "needs-sample";
  const unknownLabel = t(checking ? "wcdbSync.checking" : "wcdbSync.checkUnavailable");
  const dbLabel = !db ? unknownLabel : t(dbState === "ready" ? "wcdbSync.keyReady"
    : dbState === "partial" ? "wcdbSync.keyPartial" : "wcdbSync.keyMissing");
  const imageLabel = !image ? unknownLabel : t(imageState === "ready" ? "wcdbSync.imageVerified"
    : imageState === "needs-sample" ? "wcdbSync.imageNeedsSample"
      : imageState === "unverified" ? "wcdbSync.imageUnverified" : "wcdbSync.keyMissing");
  const imageNotice = imageFeedback === "invalid-length" ? t("wcdbSync.imageKeyLength")
    : imageFeedback === "invalid-xor" ? t("wcdbSync.invalidXorKey")
      : imageFeedback === "failed" ? t("wcdbSync.imageSaveFailed")
        : imageFeedback?.savedFor === readiness?.dataDir && image?.present
          ? t(image.verified ? "wcdbSync.imageSavedVerified"
            : image.templateAvailable ? "wcdbSync.imageSavedUnverified" : "wcdbSync.imageSavedNeedsSample")
          : "";
  const sampleHint = t("wcdbSync.imageSampleMissing");
  const tips = [
    t("wcdbSync.guideDataDir"),
    t(chatlogConfig?.found ? "wcdbSync.guideReuseDatabase" : "wcdbSync.guideDatabase"),
    t(!image?.present ? "wcdbSync.guideImageKey" : !image.templateAvailable
      ? "wcdbSync.guideImageSample" : "wcdbSync.guideImageRetry"),
    t("wcdbSync.guideSync"),
  ];
  const keyPlatform = readiness?.platform || platform;
  const canReuse = chatlogConfig?.found && steps[1] !== "done";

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
          disabled={Boolean(busy) || !status?.configured}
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

      <section className="wcdb-readiness" aria-labelledby={guideId} data-checking={checking}>
        <header className="wcdb-readiness-head wcdb-panel-row">
          <div className="wcdb-panel-row">
            <h3 id={guideId}>{t("wcdbSync.keyGuideTitle")}</h3>
            {keyPlatform && (
              <span className="wcdb-platform">
                {keyPlatform === "macos" ? t("wcdbSync.platformMac") : keyPlatform}
              </span>
            )}
          </div>
          <button type="button" className="wcdb-button wcdb-button-secondary wcdb-recheck"
            disabled={checking || Boolean(busy)} onClick={() => void refresh()}>
            {t(checking ? "wcdbSync.checking" : "wcdbSync.recheck")}
          </button>
        </header>

        {checkFailed && <p className="wcdb-check-error" role="status">{t("wcdbSync.checkFailed")}</p>}
        <ol className="wcdb-readiness-steps">
          {steps.map((step, i) => (
            <li key={i} data-step-state={step}>
              <span className="wcdb-step-number" aria-hidden="true">{step === "done" ? "✓" : i + 1}</span>
              <span>{stepLabels[i]}</span>
              <small>{t(step === "done" ? "wcdbSync.stepDone"
                : step === "active" ? "wcdbSync.stepActive" : "wcdbSync.stepPending")}</small>
            </li>
          ))}
        </ol>

        <div className="wcdb-key-cards">
          <article className="wcdb-key-card">
            <header className="wcdb-panel-row">
              <h4>{t("wcdbSync.databaseKey")}</h4>
              <span className="wcdb-key-badge" data-key-state={dbState}>{dbLabel}</span>
            </header>
            {db && (
              <div className="wcdb-key-details">
                <span>{t("wcdbSync.databaseCoverage", {
                  verified: db.verifiedDatabases.toLocaleString(locale),
                  total: db.totalDatabases.toLocaleString(locale),
                })}</span>
                {db.totalDatabases > 0 && (
                  <progress value={db.verifiedDatabases} max={db.totalDatabases}
                    aria-label={t("wcdbSync.databaseCoverageLabel")} />
                )}
                {db.keysFile && <code title={db.keysFile}>{basename(db.keysFile)}</code>}
              </div>
            )}
            {canReuse ? (
              <button type="button" className="wcdb-button wcdb-button-soft"
                onClick={() => void handleImportChatlog()} disabled={Boolean(busy)}>
                {t("wcdbSync.reuseDatabaseKeys")}
              </button>
            ) : (
              <button type="button" className="wcdb-button wcdb-button-secondary" onClick={openConfig}>
                {t("wcdbSync.openDataSettings")}
              </button>
            )}
          </article>

          <article className="wcdb-key-card">
            <header className="wcdb-panel-row">
              <h4>{t("wcdbSync.imageKey")}</h4>
              <span className="wcdb-key-badge" data-key-state={imageState}>{imageLabel}</span>
            </header>
            {image && readiness?.dataDir && (
              <div className="wcdb-key-details">
                {(image.method === "local" || image.method === "chatlog") && (
                  <span>{t("wcdbSync.imageSource", {
                    source: t(image.method === "local" ? "wcdbSync.imageSourceLocal" : "wcdbSync.imageSourceChatlog"),
                  })}</span>
                )}
                <span>{image.templateAvailable ? t("wcdbSync.imageSampleFound") : sampleHint}</span>
                {image.updatedAt && Number.isFinite(Date.parse(image.updatedAt)) && (
                  <time dateTime={image.updatedAt}>{t("wcdbSync.imageUpdatedAt", {
                    time: new Date(image.updatedAt).toLocaleString(locale),
                  })}</time>
                )}
              </div>
            )}
            <details className="wcdb-image-config">
              <summary>{t("wcdbSync.configureImage")}</summary>
              <form onSubmit={handleSaveImageKey} className="wcdb-image-form" autoComplete="off">
                {!readiness?.dataDir && <p>{t("wcdbSync.imageNeedsProfile")}</p>}
                <label className="wcdb-field">
                  <span>{t("wcdbSync.imageKeyInput")}</span>
                  <input ref={imageInput} type="password" autoComplete="off" spellCheck={false}
                    required disabled={!readiness?.dataDir || Boolean(busy)} />
                </label>
                <label className="wcdb-field">
                  <span>{t("wcdbSync.xorKeyInput")}</span>
                  <input ref={xorInput} type="password" autoComplete="off" spellCheck={false}
                    disabled={!readiness?.dataDir || Boolean(busy)} />
                  <small>{t("wcdbSync.xorKeyHint")}</small>
                </label>
                <button type="submit" className="wcdb-button wcdb-button-primary"
                  disabled={!readiness?.dataDir || Boolean(busy) || checking}>
                  {t(busy === "image" ? "wcdbSync.savingImage" : "wcdbSync.saveImage")}
                </button>
                {imageNotice && <p className="wcdb-image-notice" role="status">{imageNotice}</p>}
              </form>
            </details>
          </article>
        </div>

        {readiness && steps.some((step) => step !== "done") && (
          <div className="wcdb-guidance">
            <h4>{t("wcdbSync.nextSteps")}</h4>
            <ol>
              {tips.map((tip, i) => steps[i] !== "done" && <li key={i} value={i + 1}>{tip}</li>)}
            </ol>
          </div>
        )}
        {!!readiness?.guidance.length && (
          <details className="wcdb-server-guidance">
            <summary>{t("wcdbSync.serverGuidance")}</summary>
            <ul>{readiness.guidance.map((tip, i) => <li key={i}>{tip}</li>)}</ul>
          </details>
        )}
      </section>

      <details ref={configDrawer} className="wcdb-config-drawer" open={!status?.configured}>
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
                  disabled={Boolean(busy)}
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
                      disabled={Boolean(busy)}
                      onClick={() => void handleImportChatlog(acc.account || undefined)}
                    >
                      {t("wcdbSync.importAccount", { account: acc.account || basename(acc.dataDir) })}
                      {acc.keysFile ? t("wcdbSync.chatlogKeysFileSuffix")
                        : acc.hasDataKey ? t("wcdbSync.chatlogDataKeySuffix") : ""}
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
              placeholder={t("wcdbSync.dataDirPlaceholder")}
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
                  disabled={Boolean(busy)}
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
              placeholder={t("wcdbSync.keysFilePlaceholder")}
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
            <button type="submit" className="wcdb-button wcdb-button-primary" disabled={Boolean(busy)}>
              {t("wcdbSync.save")}
            </button>
            <button type="button" className="wcdb-button wcdb-button-secondary" onClick={handleExtractKeys} disabled={Boolean(busy)}>
              {t("wcdbSync.extractKeys")}
            </button>
          </div>
        </form>
      </details>

      {notice && <p className="wcdb-notice" role="status">{notice}</p>}
    </section>
  );
}
