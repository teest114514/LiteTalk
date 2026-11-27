import React, { useEffect, useState } from "react";
import {
  ChatlogExtensionsClient,
  type ChatlogConfigDiscovery,
  type WcdbSyncStatus,
} from "@agent-wechat/shared";
import { WcdbLegendBar } from "./wcdb-diff-helpers.tsx";
import "./wcdb-diff.css";

export function WcdbSyncPanel({
  client,
  accountId,
}: {
  client: ChatlogExtensionsClient;
  accountId: string;
}) {
  const [status, setStatus] = useState<WcdbSyncStatus | null>(null);
  const [dirs, setDirs] = useState<string[]>([]);
  const [chatlogConfig, setChatlogConfig] = useState<ChatlogConfigDiscovery | null>(null);
  const [nativeDataDir, setNativeDataDir] = useState("");
  const [keysFile, setKeysFile] = useState("");
  const [pollIntervalMs, setPollIntervalMs] = useState(1000);
  const [enabled, setEnabled] = useState(true);
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState("");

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
      setPollIntervalMs(st.pollIntervalMs || 1000);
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
  }, [accountId]);

  async function handleSave(e: React.FormEvent) {
    e.preventDefault();
    setBusy(true);
    setNotice("");
    try {
      const next = await client.configureWcdbSync(accountId, {
        enabled,
        nativeDataDir: nativeDataDir.trim(),
        keysFile: keysFile.trim(),
        pollIntervalMs,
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

  return (
    <section className="wcdb-panel">
      <h3>macOS 微信 4.x WCDB 独立库实时同步</h3>
      <WcdbLegendBar />

      {chatlogConfig?.found && (
        <div
          style={{
            padding: "10px 12px",
            borderRadius: 8,
            border: "1px solid rgba(14, 165, 233, 0.35)",
            background: "rgba(14, 165, 233, 0.08)",
            display: "grid",
            gap: 8,
          }}
        >
          <div className="wcdb-panel-row" style={{ justifyContent: "space-between" }}>
            <strong>已发现本机 chatlog 配置</strong>
            <button
              type="button"
              onClick={() => void handleImportChatlog()}
              disabled={busy}
            >
              一键复用默认账号并同步
            </button>
          </div>
          {chatlogConfig.configPath && (
            <small style={{ opacity: 0.8 }}>{chatlogConfig.configPath}</small>
          )}
          {chatlogConfig.accounts.length > 0 && (
            <div className="wcdb-panel-row">
              {chatlogConfig.accounts.map((acc) => (
                <button
                  key={`${acc.account}:${acc.dataDir}`}
                  type="button"
                  disabled={busy}
                  onClick={() => void handleImportChatlog(acc.account || undefined)}
                >
                  复用 {acc.account || acc.dataDir.split("/").pop()}
                  {acc.keysFile ? " (all_keys.json)" : acc.hasDataKey ? " (data_key)" : ""}
                </button>
              ))}
            </div>
          )}
        </div>
      )}

      {status && (
        <div className="wcdb-panel-stats">
          <div className="wcdb-stat-card">
            <div>已同步原生消息</div>
            <div className="wcdb-stat-value">{status.syncedMessages}</div>
          </div>
          <div className="wcdb-stat-card wcdb-diff-native-only">
            <div>仅原生微信库</div>
            <div className="wcdb-stat-value">{status.nativeOnlyCount}</div>
          </div>
          <div className="wcdb-stat-card wcdb-diff-agent-only">
            <div>仅本项目库</div>
            <div className="wcdb-stat-value">{status.agentOnlyCount}</div>
          </div>
          <div className="wcdb-stat-card wcdb-diff-content-diff">
            <div>内容/状态差异</div>
            <div className="wcdb-stat-value">{status.contentDiffCount}</div>
          </div>
        </div>
      )}

      <form onSubmit={handleSave} className="wcdb-panel">
        <label>
          <span>macOS 微信 4.x 数据目录（只读挂载，绝不写入）</span>
          <input
            type="text"
            value={nativeDataDir}
            onChange={(e) => setNativeDataDir(e.target.value)}
            placeholder="~/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/..."
            style={{ width: "100%" }}
          />
        </label>
        {dirs.length > 0 && (
          <div className="wcdb-panel-row">
            <span>自动发现目录：</span>
            {dirs.map((d) => (
              <button
                key={d}
                type="button"
                onClick={() => setNativeDataDir(d)}
              >
                {d.split("/").pop()}
              </button>
            ))}
          </div>
        )}

        <label>
          <span>all_keys.json 路径</span>
          <input
            type="text"
            value={keysFile}
            onChange={(e) => setKeysFile(e.target.value)}
            placeholder="/path/to/all_keys.json"
            style={{ width: "100%" }}
          />
        </label>

        <div className="wcdb-panel-row">
          <label>
            <input
              type="checkbox"
              checked={enabled}
              onChange={(e) => setEnabled(e.target.checked)}
            />{" "}
            启用后台 WAL 变更实时增量同步
          </label>
          <label>
            轮询间隔 (ms)：
            <input
              type="number"
              min={250}
              max={60000}
              value={pollIntervalMs}
              onChange={(e) => setPollIntervalMs(Number(e.target.value) || 1000)}
              style={{ width: 90, marginLeft: 4 }}
            />
          </label>
        </div>

        <div className="wcdb-panel-row">
          <button type="submit" disabled={busy}>
            保存配置
          </button>
          <button type="button" onClick={handleExtractKeys} disabled={busy}>
            Frida 提取 macOS 密钥
          </button>
          <button type="button" onClick={handleSyncNow} disabled={busy}>
            立即增量同步
          </button>
        </div>
      </form>

      {notice && <p>{notice}</p>}
      {status?.lastError && <p style={{ color: "#dc2626" }}>最近错误：{status.lastError}</p>}
    </section>
  );
}
