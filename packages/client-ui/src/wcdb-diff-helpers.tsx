import React, { useEffect, useState } from "react";
import type {
  ForwardRecord,
  ForwardRecordItem,
  MessageSyncDiff,
  NativeMediaInfo,
  RecalledSnapshot,
  WcdbDiffKind,
} from "@agent-wechat/shared";
import type { Connection } from "./connection.ts";
import "./wcdb-diff.css";

export function wcdbDiffClassName(
  kind?: WcdbDiffKind | null,
  recalled = false,
): string {
  if (recalled) return "wcdb-diff-recalled";
  switch (kind) {
    case "native_only":
      return "wcdb-diff-native-only";
    case "agent_only":
      return "wcdb-diff-agent-only";
    default:
      return "wcdb-diff-matched";
  }
}

export function wcdbDiffLabel(kind: WcdbDiffKind): string {
  switch (kind) {
    case "native_only":
      return "仅原生微信库";
    case "agent_only":
      return "仅本项目库";
    case "content_diff":
      return "已撤回";
    default:
      return "一致";
  }
}

export function WcdbDiffBadge({
  diff,
  recalled = false,
}: {
  diff?: MessageSyncDiff | null;
  recalled?: boolean;
}) {
  if (recalled) {
    return (
      <span className="wcdb-diff-badge recalled" title="该消息已被撤回">
        已撤回
      </span>
    );
  }
  if (!diff || diff.kind === "matched" || diff.kind === "content_diff") {
    return null;
  }
  const cls = diff.kind === "native_only" ? "native-only" : "agent-only";
  return (
    <span
      className={`wcdb-diff-badge ${cls}`}
      title={diff.reason ?? wcdbDiffLabel(diff.kind)}
    >
      {wcdbDiffLabel(diff.kind)}
    </span>
  );
}

export function RecalledSnapshotBox({
  snapshot,
  fallbackBody,
}: {
  snapshot?: RecalledSnapshot | null;
  fallbackBody?: string | null;
}) {
  const text = snapshot?.originalBody?.trim() || fallbackBody?.trim() || "";
  if (!snapshot && !text) return null;
  return (
    <div className="recalled-snapshot-box">
      <div className="recalled-snapshot-label">撤回前留存原文</div>
      <div style={{ whiteSpace: "pre-wrap" }}>
        {text || "[非文本消息或内容为空]"}
      </div>
    </div>
  );
}

export function WcdbLegendBar() {
  return (
    <div className="wcdb-legend-bar" aria-label="WCDB 同步差异图例">
      <span>背景色：</span>
      <span className="wcdb-diff-badge native-only">浅蓝 = 仅原生微信库</span>
      <span className="wcdb-diff-badge agent-only">浅黄 = 仅本项目库</span>
      <span className="wcdb-diff-badge recalled">浅紫 = 已撤回（含撤回内容）</span>
      <span style={{ opacity: 0.7 }}>无背景 = 双端一致</span>
    </div>
  );
}

function formatFileSize(bytes?: number | null): string {
  if (!bytes || bytes <= 0) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function mediaErrorText(err: unknown, defaultText: string): string {
  const msg = err instanceof Error ? err.message : String(err ?? "");
  if (msg === "media_expired") return "文件已过期（服务端已清理）";
  if (msg === "auth_required") return "需登录账号以下载历史媒体";
  return defaultText;
}

function ForwardMediaImage({
  connection,
  accountId,
  threadId,
  serverId,
  dataId,
  md5,
  thumbMd5,
  onZoom,
}: {
  connection?: Connection;
  accountId?: string;
  threadId?: string | null;
  serverId?: string | null;
  dataId?: string | null;
  md5?: string | null;
  thumbMd5?: string | null;
  onZoom: (src: string) => void;
}) {
  const canLoad = Boolean(
    connection && accountId && (md5 || thumbMd5 || (serverId && dataId)),
  );
  const [src, setSrc] = useState<string | null>(null);
  const [status, setStatus] = useState<"loading" | "ready" | "missing">(
    canLoad ? "loading" : "missing",
  );
  const [errorText, setErrorText] = useState<string>("[图片]（未缓存）");

  useEffect(() => {
    if (!canLoad || !connection || !accountId) {
      setStatus("missing");
      setErrorText("[图片]（未缓存）");
      return;
    }
    const controller = new AbortController();
    let objectUrl: string | null = null;
    setStatus("loading");
    setSrc(null);
    void connection.chatlog
      .fetchWcdbMediaBlob(
        accountId,
        { kind: "image", md5, thumbMd5, threadId, serverId, dataId },
        controller.signal,
      )
      .then((blob) => {
        if (controller.signal.aborted) return;
        objectUrl = URL.createObjectURL(blob);
        setSrc(objectUrl);
        setStatus("ready");
      })
      .catch((err: unknown) => {
        if (!controller.signal.aborted) {
          setErrorText(mediaErrorText(err, "[图片]（未缓存且无法下载）"));
          setStatus("missing");
        }
      });
    return () => {
      controller.abort();
      if (objectUrl) URL.revokeObjectURL(objectUrl);
    };
  }, [canLoad, connection, accountId, threadId, serverId, dataId, md5, thumbMd5]);

  if (status === "ready" && src) {
    return (
      <img
        className="forward-record-image"
        src={src}
        alt="转发图片"
        loading="lazy"
        onClick={() => onZoom(src)}
      />
    );
  }
  if (status === "loading") {
    return <span className="forward-record-media-status">正在加载图片…</span>;
  }
  return <span className="forward-record-media-status">{errorText}</span>;
}

function ForwardMediaFile({
  connection,
  accountId,
  threadId,
  serverId,
  item,
}: {
  connection?: Connection;
  accountId?: string;
  threadId?: string | null;
  serverId?: string | null;
  item: ForwardRecordItem;
}) {
  const [busy, setBusy] = useState(false);
  const [err, setErr] = useState<string | null>(null);
  const sizeLabel = formatFileSize(item.fileSize);
  const displayName =
    item.fileName || item.content.replace(/^\[文件\]\s*/, "") || "文件";
  const canDownload = Boolean(
    connection && accountId && (item.md5 || (serverId && item.dataId)),
  );

  async function downloadFile() {
    if (!canDownload || !connection || !accountId || busy) return;
    setBusy(true);
    setErr(null);
    try {
      const blob = await connection.chatlog.fetchWcdbMediaBlob(accountId, {
        kind: item.dataType === "4" ? "video" : "file",
        md5: item.md5,
        fileName: item.fileName,
        fileSize: item.fileSize,
        threadId,
        serverId,
        dataId: item.dataId,
      });
      const url = URL.createObjectURL(blob);
      const a = document.createElement("a");
      a.href = url;
      a.download = displayName;
      document.body.appendChild(a);
      a.click();
      a.remove();
      setTimeout(() => URL.revokeObjectURL(url), 10_000);
    } catch (error: unknown) {
      setErr(mediaErrorText(error, "本机未缓存且无法下载该文件"));
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="forward-record-file">
      <div className="forward-record-file-meta">
        <span>
          {item.dataType === "4" ? `🎬 ${displayName}` : `📄 ${displayName}`}
        </span>
        {sizeLabel && (
          <span className="forward-record-file-size">{sizeLabel}</span>
        )}
      </div>
      {canDownload && (
        <button
          type="button"
          className="secondary forward-record-file-btn"
          disabled={busy}
          onClick={() => void downloadFile()}
        >
          {busy ? "下载/读取中…" : "下载/保存"}
        </button>
      )}
      {err && <span className="forward-record-media-status">{err}</span>}
    </div>
  );
}

function ForwardRecordItemList({
  items,
  connection,
  accountId,
  threadId,
  serverId,
  onZoom,
  depth = 0,
}: {
  items: ForwardRecordItem[];
  connection?: Connection;
  accountId?: string;
  threadId?: string | null;
  serverId?: string | null;
  onZoom: (src: string) => void;
  depth?: number;
}) {
  return (
    <div className="forward-record-list" style={{ marginLeft: depth * 14 }}>
      {items.map((item, idx) => (
        <div key={idx} className="forward-record-row">
          <div className="forward-record-row-head">
            <strong>{item.sender || "未知发送者"}</strong>
            {item.time && (
              <span className="forward-record-time">{item.time}</span>
            )}
          </div>
          <div className="forward-record-row-body">
            {item.dataType === "2" ? (
              <ForwardMediaImage
                connection={connection}
                accountId={accountId}
                threadId={threadId}
                serverId={serverId}
                dataId={item.dataId}
                md5={item.md5}
                thumbMd5={item.thumbMd5}
                onZoom={onZoom}
              />
            ) : item.dataType === "8" || item.dataType === "4" ? (
              <ForwardMediaFile
                connection={connection}
                accountId={accountId}
                threadId={threadId}
                serverId={serverId}
                item={item}
              />
            ) : item.dataType === "5" && item.linkUrl ? (
              <a
                href={item.linkUrl}
                target="_blank"
                rel="noopener noreferrer"
                className="forward-record-link"
              >
                {item.fileName || item.content}
              </a>
            ) : (
              item.content
            )}
          </div>
          {item.children && item.children.length > 0 && (
            <ForwardRecordItemList
              items={item.children}
              connection={connection}
              accountId={accountId}
              threadId={threadId}
              serverId={serverId}
              onZoom={onZoom}
              depth={depth + 1}
            />
          )}
        </div>
      ))}
    </div>
  );
}

export function ForwardRecordCard({
  record,
  connection,
  accountId,
  threadId,
  serverId,
}: {
  record: ForwardRecord;
  connection?: Connection;
  accountId?: string;
  threadId?: string | null;
  serverId?: string | null;
}) {
  const [open, setOpen] = useState(false);
  const [zoomSrc, setZoomSrc] = useState<string | null>(null);
  const previewItems = record.items.slice(0, 4);
  return (
    <>
      <button
        type="button"
        className="forward-record-card"
        onClick={() => setOpen(true)}
      >
        <div className="forward-record-title">{record.title || "聊天记录"}</div>
        <div className="forward-record-preview">
          {previewItems.length > 0 ? (
            previewItems.map((item, idx) => (
              <div key={idx} className="forward-record-preview-line">
                {item.sender ? `${item.sender}: ` : ""}
                {item.content.replace(/\s+/g, " ")}
              </div>
            ))
          ) : (
            <div className="forward-record-preview-line">
              {record.desc || "点击查看合并转发详情"}
            </div>
          )}
        </div>
        <div className="forward-record-footer">
          聊天记录 · 共 {record.items.length} 条
        </div>
      </button>
      {open && (
        <div
          className="overlay-backdrop"
          onClick={() => {
            setZoomSrc(null);
            setOpen(false);
          }}
          role="presentation"
        >
          <section
            className="modal forward-record-modal"
            role="dialog"
            aria-modal="true"
            aria-label={record.title || "聊天记录"}
            onClick={(e) => e.stopPropagation()}
          >
            <div className="modal-head">
              <h2>{record.title || "聊天记录"}</h2>
              <button
                type="button"
                className="secondary"
                onClick={() => {
                  setZoomSrc(null);
                  setOpen(false);
                }}
              >
                关闭
              </button>
            </div>
            <div className="modal-body">
              {record.items.length > 0 ? (
                <ForwardRecordItemList
                  items={record.items}
                  connection={connection}
                  accountId={accountId}
                  threadId={threadId}
                  serverId={serverId}
                  onZoom={(src) => setZoomSrc(src)}
                />
              ) : (
                <p style={{ whiteSpace: "pre-wrap" }}>
                  {record.desc || "无详细记录内容"}
                </p>
              )}
            </div>
          </section>
        </div>
      )}
      {zoomSrc && (
        <div
          className="forward-record-lightbox"
          onClick={() => setZoomSrc(null)}
          role="presentation"
        >
          <img src={zoomSrc} alt="大图预览" />
        </div>
      )}
    </>
  );
}

export function NativeMediaBubble({
  connection,
  accountId,
  threadId,
  serverId,
  media,
  fallbackBody,
}: {
  connection: Connection;
  accountId: string;
  threadId?: string | null;
  serverId: string;
  media: NativeMediaInfo;
  fallbackBody?: string | null;
}) {
  const [url, setUrl] = useState<string | null>(null);
  const [status, setStatus] = useState<"idle" | "loading" | "ready" | "missing">(
    media.kind === "image" ? "loading" : "idle",
  );
  const [errorText, setErrorText] = useState<string | null>(null);
  const [zoomed, setZoomed] = useState(false);

  useEffect(() => {
    if (media.kind !== "image") return;
    if (!media.md5 && !serverId) {
      setStatus("missing");
      setErrorText("[图片]（未缓存）");
      return;
    }
    const controller = new AbortController();
    let objectUrl: string | null = null;
    setStatus("loading");
    setErrorText(null);
    setUrl(null);
    void connection.chatlog
      .fetchWcdbMediaBlob(
        accountId,
        { kind: "image", md5: media.md5, threadId, serverId },
        controller.signal,
      )
      .then((blob) => {
        if (controller.signal.aborted) return;
        objectUrl = URL.createObjectURL(blob);
        setUrl(objectUrl);
        setStatus("ready");
      })
      .catch((err: unknown) => {
        if (!controller.signal.aborted) {
          setErrorText(mediaErrorText(err, "[图片]（未缓存且无法下载）"));
          setStatus("missing");
        }
      });
    return () => {
      controller.abort();
      if (objectUrl) URL.revokeObjectURL(objectUrl);
    };
  }, [connection, accountId, threadId, serverId, media.kind, media.md5]);

  useEffect(
    () => () => {
      if (url && media.kind !== "image") URL.revokeObjectURL(url);
    },
    [url, media.kind],
  );

  async function loadOnDemand() {
    if (status === "loading") return;
    setStatus("loading");
    setErrorText(null);
    try {
      const kind =
        media.kind === "video" || media.kind === "voice" || media.kind === "file"
          ? media.kind
          : "file";
      const blob = await connection.chatlog.fetchWcdbMediaBlob(accountId, {
        kind,
        md5: media.md5,
        fileName: media.fileName,
        fileSize: media.fileSize,
        serverId,
        threadId,
      });
      const nextUrl = URL.createObjectURL(blob);
      if (kind === "file") {
        const a = document.createElement("a");
        a.href = nextUrl;
        a.download = media.fileName || `file-${serverId}`;
        document.body.appendChild(a);
        a.click();
        a.remove();
        setTimeout(() => URL.revokeObjectURL(nextUrl), 10_000);
        setStatus("idle");
        return;
      }
      setUrl((prev) => {
        if (prev) URL.revokeObjectURL(prev);
        return nextUrl;
      });
      setStatus("ready");
    } catch (err: unknown) {
      const fallback =
        media.kind === "video"
          ? "本机未缓存且无法下载视频"
          : media.kind === "voice"
            ? "本机未找到且无法下载语音"
            : "本机未缓存且无法下载该文件";
      setErrorText(mediaErrorText(err, fallback));
      setStatus("missing");
    }
  }

  if (media.kind === "image") {
    if (status === "ready" && url) {
      return (
        <>
          <img
            className="wcdb-native-image"
            src={url}
            alt="图片"
            loading="lazy"
            onClick={() => setZoomed(true)}
          />
          {zoomed && (
            <div
              className="forward-record-lightbox"
              onClick={() => setZoomed(false)}
              role="presentation"
            >
              <img src={url} alt="大图预览" />
            </div>
          )}
        </>
      );
    }
    return (
      <p className="forward-record-media-status">
        {status === "loading"
          ? "正在加载图片…"
          : errorText || "[图片]（未缓存且无法下载）"}
      </p>
    );
  }

  if (media.kind === "video") {
    if (status === "ready" && url) {
      return (
        <video
          className="wcdb-native-video"
          src={url}
          controls
          autoPlay
          playsInline
        />
      );
    }
    const dur = media.durationSecs ? ` ${media.durationSecs}"` : "";
    const size = formatFileSize(media.fileSize);
    return (
      <div className="wcdb-native-media-card">
        <span>
          🎬 视频{dur}
          {size ? ` · ${size}` : ""}
        </span>
        <button
          type="button"
          className="secondary forward-record-file-btn"
          disabled={status === "loading"}
          onClick={() => void loadOnDemand()}
        >
          {status === "loading" ? "下载/加载中…" : "播放视频"}
        </button>
        {status === "missing" && (
          <span className="forward-record-media-status">
            {errorText || "本机未缓存且无法下载视频"}
          </span>
        )}
      </div>
    );
  }

  if (media.kind === "voice") {
    if (status === "ready" && url) {
      return (
        <audio className="wcdb-native-voice" src={url} controls autoPlay />
      );
    }
    const dur = media.durationSecs ? ` ${media.durationSecs}"` : "";
    return (
      <div className="wcdb-native-media-card">
        <span>🔊 语音{dur}</span>
        <button
          type="button"
          className="secondary forward-record-file-btn"
          disabled={status === "loading"}
          onClick={() => void loadOnDemand()}
        >
          {status === "loading" ? "下载/解码中…" : "播放语音"}
        </button>
        {status === "missing" && (
          <span className="forward-record-media-status">
            {errorText || "本机未找到且无法下载语音"}
          </span>
        )}
      </div>
    );
  }

  if (media.kind === "file") {
    const name =
      media.fileName || fallbackBody?.replace(/^\[文件\]\s*/, "") || "文件";
    const size = formatFileSize(media.fileSize);
    return (
      <div className="wcdb-native-media-card">
        <span>
          📄 {name}
          {size ? ` · ${size}` : ""}
        </span>
        <button
          type="button"
          className="secondary forward-record-file-btn"
          disabled={status === "loading"}
          onClick={() => void loadOnDemand()}
        >
          {status === "loading" ? "下载/读取中…" : "下载/保存"}
        </button>
        {status === "missing" && (
          <span className="forward-record-media-status">
            {errorText || "本机未缓存且无法下载该文件"}
          </span>
        )}
      </div>
    );
  }

  return <p>{fallbackBody || "[原生微信媒体消息]"}</p>;
}
