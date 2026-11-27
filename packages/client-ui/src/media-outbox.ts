import {
  NativeApiError,
  type ImageSendQuality,
  type MediaJob,
  type MediaKind,
  type NativeMessage,
  type NativeWeChatClient,
  type VideoSendQuality,
} from "@agent-wechat/shared";
import { pause, readableError } from "./session.ts";
import { validateAttachmentSource } from "./composer-attachments.ts";
import { t } from "./i18n.ts";

export type PendingMedia = {
  key: string;
  threadId: string;
  name: string;
  kind: MediaKind;
  size: number;
  videoQuality?: VideoSendQuality;
  imageQuality?: ImageSendQuality;
  stage:
    | "uploading"
    | "submitting"
    | "checking"
    | "failed"
    | "cancelled"
    | "job";
  sourceId?: string;
  job?: MediaJob;
  uncertain?: boolean;
  error?: string;
};
type FileSource = {
  name: string;
  type: string;
  size: number;
  arrayBuffer(): Promise<ArrayBuffer>;
};
type Storage = { read(): PendingMedia[]; write(value: PendingMedia[]): void };
export type MediaOutboxHooks = {
  onMessageCommitted?: (messageId: string) => void;
};
/** `original` also offers an image's full-resolution copy or a video's unchanged file. */
export type SendQuality = "normal" | "original";
/** Image sends name a quality only for originals, so standard requests stay as before. */
function qualityFields(kind: MediaKind, quality: SendQuality) {
  if (kind === "video") return { videoQuality: quality };
  if (kind === "image" && quality === "original")
    return { imageQuality: "original" as const };
  return {};
}
const ended = new Set([
  "accepted",
  "failed",
  "cancelled",
  "needs_review",
  "partial",
]);

function pendingMediaMessageIds(job: MediaJob | undefined): string[] {
  const ids = (job?.result as { messageIds?: unknown } | undefined)?.messageIds;
  return Array.isArray(ids)
    ? ids.filter((id): id is string => typeof id === "string" && id.length > 0)
    : [];
}

export function isPendingMediaCommitted(
  item: PendingMedia,
  messages: readonly Pick<NativeMessage, "id" | "serverId">[],
): boolean {
  if (item.job?.state !== "accepted") return false;
  const ids = pendingMediaMessageIds(item.job);
  return ids.length > 0
    ? ids.every((id) => messages.some((message) => message.id === id))
    : !!item.job.serverMessageId &&
        messages.some(
          (message) => message.serverId === item.job!.serverMessageId,
        );
}

/** One account owns each queue. Checking an uncertain submission never sends it again. */
export class MediaOutbox {
  private client: NativeWeChatClient;
  private account: string;
  private storage: Storage;
  private hooks?: MediaOutboxHooks;
  private value: PendingMedia[];
  private listeners = new Set<() => void>();
  private controller = new AbortController();
  private uploads = new Map<string, AbortController>();
  private watching = new Set<string>();
  private committedIds = new Set<string>();
  constructor(
    client: NativeWeChatClient,
    account: string,
    storage: Storage,
    hooks?: MediaOutboxHooks,
  ) {
    this.client = client;
    this.account = account;
    this.storage = storage;
    this.hooks = hooks;
    this.value = storage.read().map((item) =>
      item.stage === "uploading"
        ? {
            ...item,
            stage: "failed",
            error: t("mediaOutbox.uploadInterruptedChooseFileAgain"),
          }
        : item,
    );
    queueMicrotask(() => {
      for (const item of this.value)
        if (item.sourceId || item.job) void this.check(item.key);
    });
  }
  snapshot = (): PendingMedia[] => this.value;
  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };
  private update(key: string, patch: Partial<PendingMedia>): void {
    if (this.controller.signal.aborted) return;
    this.value = this.value.map((item) =>
      item.key === key ? { ...item, ...patch } : item,
    );
    this.storage.write(this.value.slice(-50));
    for (const listener of this.listeners) listener();
  }
  close(): void {
    this.controller.abort();
    this.listeners.clear();
  }
  dismiss(key: string): void {
    this.value = this.value.filter((item) => item.key !== key);
    this.storage.write(this.value);
    for (const listener of this.listeners) listener();
  }
  async send(
    threadId: string,
    file: FileSource,
    kind: MediaKind,
    quality: SendQuality = "normal",
  ): Promise<void> {
    if (this.controller.signal.aborted) return;
    if (!threadId || !["file", "image", "video", "voice"].includes(kind))
      throw new Error("Choose a conversation and attachment type.");
    validateAttachmentSource(file, kind === "voice" ? "image" : kind as "image" | "video" | "file");
    const key = crypto.randomUUID();
    this.value = [
      ...this.value,
      {
        key,
        threadId,
        name: file.name,
        kind,
        size: file.size,
        ...qualityFields(kind, quality),
        stage: "uploading",
      },
    ];
    this.update(key, {});
    const upload = new AbortController();
    this.uploads.set(key, upload);
    let submitted = false;
    try {
      const source = await this.client.upload(
        this.account,
        file instanceof Blob ? file : new Uint8Array(await file.arrayBuffer()),
        file.name,
        file.type || "application/octet-stream",
        AbortSignal.any([upload.signal, this.controller.signal]),
      );
      if (upload.signal.aborted || this.controller.signal.aborted) return;
      this.update(key, { sourceId: source.id, stage: "submitting" });
      submitted = true;
      const job = await this.client.sendMedia(
        this.account,
        {
          threadId,
          kind,
          sourceId: source.id,
          standardSourceId: null,
          thumbnailSourceId: null,
          playSeconds: null,
          durationMs: null,
          ...qualityFields(kind, quality),
        },
        key,
      );
      this.accept(key, job);
      void this.watch(key);
    } catch (error) {
      if (!upload.signal.aborted)
        this.update(key, {
          stage: submitted ? "checking" : "failed",
          uncertain: submitted,
          error: readableError(error),
        });
    } finally {
      this.uploads.delete(key);
    }
  }
  reconcileMessages(
    messages: readonly Pick<NativeMessage, "id" | "serverId">[],
  ): void {
    if (this.controller.signal.aborted || !messages.length) return;
    const next = this.value.filter(
      (item) => !isPendingMediaCommitted(item, messages),
    );
    if (next.length === this.value.length) return;
    this.value = next;
    this.storage.write(this.value);
    for (const listener of this.listeners) listener();
  }
  markMessageCommitted(messageId: string): void {
    if (this.controller.signal.aborted || !messageId) return;
    this.committedIds.add(messageId);
    const next = this.value.filter((item) => {
      if (item.job?.state !== "accepted") return true;
      const ids = pendingMediaMessageIds(item.job);
      return !(ids.length > 0 && ids.every((id) => this.committedIds.has(id)));
    });
    if (next.length === this.value.length) return;
    this.value = next;
    this.storage.write(this.value);
    for (const listener of this.listeners) listener();
  }
  private accept(key: string, job: MediaJob): void {
    if (
      !job ||
      job.accountId !== this.account ||
      job.kind !== "send" ||
      !job.id
    )
      throw new Error("Attachment receipt belongs to another account.");
    const ids = pendingMediaMessageIds(job);
    if (
      job.state === "accepted" &&
      ids.length > 0 &&
      ids.every((id) => this.committedIds.has(id))
    ) {
      this.dismiss(key);
      return;
    }
    this.update(key, {
      job,
      stage: "job",
      uncertain: job.state === "needs_review",
      error: job.state === "failed"
        ? job.reason === "image_decode_limit"
          ? t("mediaOutbox.imageTooLargeProcessResize")
          : job.reason === "image_decode_failed"
            ? t("mediaOutbox.couldnTReadImageTry")
            : undefined
        : undefined,
    });
  }
  private async pruneIfProjected(key: string, job: MediaJob): Promise<boolean> {
    if (job.state !== "accepted" || this.controller.signal.aborted)
      return false;
    const result = job.result as
      | { profileProjection?: unknown; messageIds?: unknown }
      | undefined;
    const projected = result?.profileProjection === "complete";
    const ids = pendingMediaMessageIds(job);
    if (ids.length > 0 && typeof this.client.message === "function") {
      let allSettled = true;
      for (const id of ids) {
        try {
          await this.client.message(this.account, id);
          this.hooks?.onMessageCommitted?.(id);
        } catch (error) {
          if (
            projected &&
            error instanceof NativeApiError &&
            (error.status === 404 || error.code === "not_found")
          ) {
            continue;
          }
          allSettled = false;
          break;
        }
      }
      if (allSettled && !this.controller.signal.aborted) {
        for (const id of ids) this.committedIds.add(id);
        this.dismiss(key);
        return true;
      }
      return false;
    }
    if (projected && job.serverMessageId && job.updatedAt) {
      const updated = Date.parse(job.updatedAt);
      if (Number.isFinite(updated) && Date.now() - updated > 60_000) {
        this.dismiss(key);
        return true;
      }
    }
    return false;
  }
  async check(key: string): Promise<void> {
    const item = this.value.find((item) => item.key === key);
    if (!item || this.controller.signal.aborted) return;
    try {
      const job = item.job
        ? await this.client.job(
            this.account,
            item.job.id,
            this.controller.signal,
          )
        : await this.client.sendByKey(this.account, key);
      if (!("phase" in job)) throw new Error("Expected an attachment receipt.");
      this.accept(key, job);
      if (job.state === "accepted") {
        await this.pruneIfProjected(key, job);
        return;
      }
      void this.watch(key);
    } catch (error) {
      if (
        item.job?.state === "accepted" &&
        error instanceof NativeApiError &&
        (error.status === 404 ||
          error.code === "not_found" ||
          error.code === "media_job_not_found" ||
          error.code === "media_job_expired")
      ) {
        this.dismiss(key);
        return;
      }
      this.update(key, { error: readableError(error) });
    }
  }
  private async watch(key: string): Promise<void> {
    if (this.watching.has(key)) return;
    this.watching.add(key);
    try {
      while (!this.controller.signal.aborted) {
        const item = this.value.find((item) => item.key === key);
        if (!item?.job || ended.has(item.job.state)) {
          if (item?.job?.state === "accepted") {
            for (const id of pendingMediaMessageIds(item.job)) {
              this.hooks?.onMessageCommitted?.(id);
            }
          }
          return;
        }
        await pause(800, this.controller.signal);
        if (this.controller.signal.aborted) return;
        const job = await this.client.job(
          this.account,
          item.job.id,
          this.controller.signal,
        );
        this.accept(key, job);
      }
    } catch (error) {
      this.update(key, { error: readableError(error) });
    } finally {
      this.watching.delete(key);
    }
  }
  async cancel(key: string): Promise<void> {
    const item = this.value.find((item) => item.key === key);
    if (!item) return;
    const upload = this.uploads.get(key);
    if (upload && !item.sourceId) {
      upload.abort();
      this.update(key, { stage: "cancelled" });
      return;
    }
    if (!item.job) return;
    try {
      this.accept(key, await this.client.cancelJob(this.account, item.job.id));
    } catch (error) {
      this.update(key, { error: readableError(error) });
    }
  }
  async retry(key: string): Promise<void> {
    const item = this.value.find((item) => item.key === key);
    if (!item?.job?.retryable || item.uncertain) return;
    try {
      this.accept(key, await this.client.retryJob(this.account, item.job.id));
      void this.watch(key);
    } catch (error) {
      this.update(key, { error: readableError(error) });
    }
  }
}
