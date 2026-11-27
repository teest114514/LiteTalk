/**
 * Client helpers and types for macOS WCDB 4.x sync, message diff overlays,
 * local recall content retention, group mentions index, and Streamable HTTP MCP.
 */

export type WcdbDiffKind =
  | "matched"
  | "native_only"
  | "agent_only"
  | "content_diff";

export interface RecalledSnapshot {
  threadId: string;
  serverId: string;
  messageId?: string | null;
  senderId?: string | null;
  type: number;
  appMessageType?: number | null;
  originalBody?: string | null;
  originalQuote?: unknown | null;
  originalLink?: unknown | null;
  mediaSummary?: unknown | null;
  createdAt?: number | null;
  capturedAt: string;
}

export interface MentionRecord {
  id: number;
  threadId: string;
  serverId: string;
  messageId?: string | null;
  senderId?: string | null;
  mentionKind: "direct" | "all";
  summary: string;
  createdAt: number;
  source: string;
  indexedAt: string;
}

export interface MentionPage {
  items: MentionRecord[];
  total: number;
  hasMore: boolean;
  nextCursor: string | null;
}

export interface WcdbSyncConfig {
  enabled: boolean;
  nativeDataDir: string;
  keysFile: string;
  pollIntervalMs: number;
}

export interface WcdbDatabaseKeyState {
  present: boolean;
  verifiedDatabases: number;
  totalDatabases: number;
  keysFile: string | null;
}

export interface WcdbImageKeyState {
  present: boolean;
  verified: boolean;
  method: string | null;
  templateAvailable: boolean;
  updatedAt: string | null;
}

export interface WcdbKeyReadiness {
  platform: string;
  dataDir: string | null;
  databaseKey: WcdbDatabaseKeyState;
  imageKey: WcdbImageKeyState;
  guidance: string[];
}

export interface WcdbMessageCategoryStats {
  total: number;
  group: number;
  direct: number;
  officialAccount: number;
  serviceAccount: number;
  filehelper: number;
  other: number;
}

export interface WcdbSyncStatus {
  configured: boolean;
  enabled: boolean;
  running: boolean;
  nativeDataDir: string | null;
  keysFile: string | null;
  pollIntervalMs: number;
  syncedMessages: number;
  nativeTotalMessages?: number | null;
  agentTotalMessages?: number | null;
  syncRate?: number | null;
  categoryStats?: WcdbMessageCategoryStats;
  nativeOnlyCount: number;
  agentOnlyCount: number;
  contentDiffCount: number;
  matchedCount: number;
  lastSyncAt: string | null;
  lastError: string | null;
}

export interface WcdbSyncRunResult {
  shardsScanned: number;
  shardsSkippedUnchanged: number;
  messagesSynced: number;
  mentionsIndexed: number;
  diffsRecorded: number;
  changedThreadIds?: string[];
  changedThreadIdsTruncated?: boolean;
}

export interface StickerOverlay {
  cdnUrl?: string | null;
  thumbUrl?: string | null;
  width?: number | null;
  height?: number | null;
}

export interface ForwardRecordItem {
  sender?: string | null;
  time?: string | null;
  dataType: string;
  content: string;
  md5?: string | null;
  thumbMd5?: string | null;
  dataId?: string | null;
  fileName?: string | null;
  fileSize?: number | null;
  dataFmt?: string | null;
  linkUrl?: string | null;
  children?: ForwardRecordItem[];
}

export interface ForwardRecord {
  title: string;
  desc?: string | null;
  items: ForwardRecordItem[];
}

export interface NativeMediaInfo {
  kind: "image" | "video" | "voice" | "file" | string;
  md5?: string | null;
  fileName?: string | null;
  fileSize?: number | null;
  durationSecs?: number | null;
}

export interface NativeWcdbMessage {
  threadId: string;
  serverId: string;
  localId: number;
  dbShard: string;
  tableName: string;
  senderId?: string | null;
  type: number;
  appMessageType?: number | null;
  body?: string | null;
  stickerCdnUrl?: string | null;
  stickerThumbUrl?: string | null;
  stickerWidth?: number | null;
  stickerHeight?: number | null;
  forwardRecord?: ForwardRecord | null;
  media?: NativeMediaInfo | null;
  isRecalled: boolean;
  createdAt: number;
  syncedAt: string;
}

export interface MessageSyncDiff {
  threadId: string;
  serverId: string;
  kind: WcdbDiffKind;
  reason?: string | null;
  nativeBody?: string | null;
  agentBody?: string | null;
  nativeRecalled: boolean;
  agentRecalled: boolean;
  updatedAt: string;
}

export interface NativeHistoryCursor {
  beforeTs: number;
  beforeLocalId: number;
}

export interface ThreadWcdbOverlay {
  threadId: string;
  diffs: MessageSyncDiff[];
  nativeOnlyMessages: NativeWcdbMessage[];
  recalledSnapshots: RecalledSnapshot[];
  stickersByServerId?: Record<string, StickerOverlay>;
  forwardsByServerId?: Record<string, ForwardRecord>;
  hasMoreNative?: boolean;
  oldestNativeCursor?: NativeHistoryCursor | null;
}

export interface KeyExtractResult {
  dataDir: string;
  keysFile: string;
  verifiedDatabases: number;
  method: string;
}

export interface ChatlogAccountCandidate {
  account: string;
  platform: string;
  version: number;
  fullVersion: string;
  dataDir: string;
  keysFile?: string | null;
  hasDataKey: boolean;
  workDir?: string | null;
  isLastAccount: boolean;
}

export interface ChatlogConfigDiscovery {
  found: boolean;
  configPath?: string | null;
  lastAccount?: string | null;
  accounts: ChatlogAccountCandidate[];
}

/**
 * Typed HTTP client for the Chatlog extension endpoints on an `agent-wechat` daemon.
 */
export class ChatlogExtensionsClient {
  private readonly baseUrl: string;
  private readonly token: string;
  private readonly fetchImpl: typeof fetch;

  constructor(
    baseUrl: string,
    token: string,
    fetchImpl: typeof fetch = globalThis.fetch.bind(globalThis),
  ) {
    this.baseUrl = baseUrl.replace(/\/+$/, "");
    this.token = token;
    this.fetchImpl = fetchImpl;
  }

  private async request<T>(
    method: string,
    path: string,
    body?: unknown,
    signal?: AbortSignal,
  ): Promise<T> {
    const res = await this.fetchImpl(`${this.baseUrl}${path}`, {
      method,
      headers: {
        authorization: `Bearer ${this.token}`,
        ...(body !== undefined ? { "content-type": "application/json" } : {}),
      },
      body: body !== undefined ? JSON.stringify(body) : undefined,
      signal,
    });
    if (!res.ok) {
      const text = await res.text().catch(() => "");
      throw new Error(`HTTP ${res.status}: ${text || res.statusText}`);
    }
    return (await res.json()) as T;
  }

  listMentions(
    accountId: string,
    params?: {
      kind?: "direct" | "all";
      threadId?: string;
      query?: string;
      limit?: number;
      cursor?: string;
    },
    signal?: AbortSignal,
  ): Promise<MentionPage> {
    const qs = new URLSearchParams();
    if (params?.kind) qs.set("kind", params.kind);
    if (params?.threadId) qs.set("threadId", params.threadId);
    if (params?.query) qs.set("query", params.query);
    if (params?.limit) qs.set("limit", String(params.limit));
    if (params?.cursor) qs.set("cursor", params.cursor);
    const suffix = qs.toString() ? `?${qs.toString()}` : "";
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/mentions${suffix}`,
      undefined,
      signal,
    );
  }

  backfillMentions(
    accountId: string,
    signal?: AbortSignal,
  ): Promise<{ accountId: string; indexed: number }> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/mentions/backfill`,
      undefined,
      signal,
    );
  }

  listRecalledSnapshots(
    accountId: string,
    params?: { threadId?: string; limit?: number },
    signal?: AbortSignal,
  ): Promise<{ items: RecalledSnapshot[] }> {
    const qs = new URLSearchParams();
    if (params?.threadId) qs.set("threadId", params.threadId);
    if (params?.limit) qs.set("limit", String(params.limit));
    const suffix = qs.toString() ? `?${qs.toString()}` : "";
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/recalls/snapshots${suffix}`,
      undefined,
      signal,
    );
  }

  discoverMacosWcdbDirs(
    accountId: string,
    signal?: AbortSignal,
  ): Promise<{
    platform: string;
    dataDirs: string[];
    chatlogConfig?: ChatlogConfigDiscovery;
  }> {
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/discover`,
      undefined,
      signal,
    );
  }

  /** Check the account's locally supplied database and image keys. */
  getWcdbKeyReadiness(
    accountId: string,
    params?: { nativeDataDir?: string },
    signal?: AbortSignal,
  ): Promise<WcdbKeyReadiness> {
    const qs = new URLSearchParams();
    if (params?.nativeDataDir !== undefined)
      qs.set("nativeDataDir", params.nativeDataDir);
    const suffix = qs.size > 0 ? `?${qs.toString()}` : "";
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/keys/status${suffix}`,
      undefined,
      signal,
    );
  }

  /** Save an image key on the daemon and return readiness metadata, not the key. */
  saveWcdbImageKey(
    accountId: string,
    input: { imgKey: string; xorKey?: number; nativeDataDir?: string },
    signal?: AbortSignal,
  ): Promise<WcdbKeyReadiness> {
    return this.request(
      "PUT",
      `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/keys/image`,
      input,
      signal,
    );
  }

  importFromLocalChatlog(
    accountId: string,
    input?: { chatlogAccount?: string; syncNow?: boolean },
    signal?: AbortSignal,
  ): Promise<{ status: WcdbSyncStatus; syncResult?: WcdbSyncRunResult | null }> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/import-chatlog`,
      input ?? { syncNow: true },
      signal,
    );
  }

  getWcdbSyncStatus(
    accountId: string,
    signal?: AbortSignal,
  ): Promise<WcdbSyncStatus> {
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/status`,
      undefined,
      signal,
    );
  }

  configureWcdbSync(
    accountId: string,
    config: WcdbSyncConfig,
    signal?: AbortSignal,
  ): Promise<WcdbSyncStatus> {
    return this.request(
      "PUT",
      `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/config`,
      config,
      signal,
    );
  }

  extractMacosWcdbKeys(
    accountId: string,
    input: {
      nativeDataDir: string;
      wechatAppBinary?: string;
      outputKeysFile?: string;
      timeoutSeconds?: number;
    },
    signal?: AbortSignal,
  ): Promise<KeyExtractResult> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/extract-keys`,
      input,
      signal,
    );
  }

  runWcdbSyncNow(
    accountId: string,
    signal?: AbortSignal,
  ): Promise<WcdbSyncRunResult> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/run`,
      undefined,
      signal,
    );
  }

  getThreadWcdbOverlay(
    accountId: string,
    threadId: string,
    signal?: AbortSignal,
    opts?: {
      limit?: number;
      afterTs?: number;
      beforeTs?: number;
      beforeLocalId?: number;
    },
  ): Promise<ThreadWcdbOverlay> {
    const qs = new URLSearchParams();
    if (opts?.limit) qs.set("limit", String(opts.limit));
    if (opts?.afterTs !== undefined) qs.set("afterTs", String(opts.afterTs));
    if (opts?.beforeTs !== undefined) qs.set("beforeTs", String(opts.beforeTs));
    if (opts?.beforeLocalId !== undefined)
      qs.set("beforeLocalId", String(opts.beforeLocalId));
    const suffix = qs.toString() ? `?${qs.toString()}` : "";
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/threads/${encodeURIComponent(threadId)}/wcdb-overlay${suffix}`,
      undefined,
      signal,
    );
  }

  async fetchWcdbStickerBlob(
    accountId: string,
    cdnUrl: string,
    signal?: AbortSignal,
    opts?: { threadId?: string | null; serverId?: string | null },
  ): Promise<Blob> {
    const qs = new URLSearchParams();
    if (cdnUrl) qs.set("url", cdnUrl);
    if (opts?.threadId) qs.set("threadId", opts.threadId);
    if (opts?.serverId) qs.set("serverId", opts.serverId);
    const path = `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/sticker?${qs.toString()}`;
    const res = await this.fetchImpl(`${this.baseUrl}${path}`, {
      method: "GET",
      headers: { authorization: `Bearer ${this.token}` },
      signal,
    });
    if (!res.ok) {
      throw new Error(`HTTP ${res.status}`);
    }
    return await res.blob();
  }

  async fetchMessageStickerFallbackBlob(
    accountId: string,
    messageId: string,
    signal?: AbortSignal,
  ): Promise<Blob> {
    const path = `/v1/accounts/${encodeURIComponent(accountId)}/messages/${encodeURIComponent(messageId)}/sticker-fallback`;
    const res = await this.fetchImpl(`${this.baseUrl}${path}`, {
      method: "GET",
      headers: { authorization: `Bearer ${this.token}` },
      signal,
    });
    if (!res.ok) {
      throw new Error(`HTTP ${res.status}`);
    }
    return await res.blob();
  }

  async fetchWcdbMediaBlob(
    accountId: string,
    opts: {
      kind: "image" | "video" | "file" | "voice";
      md5?: string | null;
      thumbMd5?: string | null;
      fileName?: string | null;
      fileSize?: number | null;
      serverId?: string | null;
      threadId?: string | null;
      dataId?: string | null;
    },
    signal?: AbortSignal,
  ): Promise<Blob> {
    const qs = new URLSearchParams({ kind: opts.kind });
    if (opts.md5) qs.set("md5", opts.md5);
    if (opts.thumbMd5) qs.set("thumbMd5", opts.thumbMd5);
    if (opts.fileName) qs.set("fileName", opts.fileName);
    if (opts.fileSize) qs.set("fileSize", String(opts.fileSize));
    if (opts.serverId) qs.set("serverId", opts.serverId);
    if (opts.threadId) qs.set("threadId", opts.threadId);
    if (opts.dataId) qs.set("dataId", opts.dataId);
    const path = `/v1/accounts/${encodeURIComponent(accountId)}/wcdb-sync/media?${qs.toString()}`;
    const res = await this.fetchImpl(`${this.baseUrl}${path}`, {
      method: "GET",
      headers: { authorization: `Bearer ${this.token}` },
      signal,
    });
    if (!res.ok) {
      if (res.status === 410) throw new Error("media_expired");
      if (res.status === 401) throw new Error("auth_required");
      throw new Error(`HTTP ${res.status}`);
    }
    return await res.blob();
  }

  getMcpSettings(
    accountId: string,
    signal?: AbortSignal,
  ): Promise<McpSettingsStatus> {
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/mcp/settings`,
      undefined,
      signal,
    );
  }

  testMcpConnection(
    accountId: string,
    input: { target: "local" | "remote"; remoteOrigin?: string },
    signal?: AbortSignal,
  ): Promise<McpTestResult> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/mcp/test`,
      input,
      signal,
    );
  }

  updateMcpSettings(
    accountId: string,
    input: {
      enabled?: boolean;
      writesEnabled?: boolean;
      rotateLocalToken?: boolean;
      remoteEnabled?: boolean;
      remoteOrigin?: string;
      rotateRemoteToken?: boolean;
    },
    signal?: AbortSignal,
  ): Promise<McpSettingsStatus> {
    return this.request(
      "PUT",
      `/v1/accounts/${encodeURIComponent(accountId)}/mcp/settings`,
      input,
      signal,
    );
  }

  importMcpFromChatlog(
    accountId: string,
    input?: { chatlogAccount?: string },
    signal?: AbortSignal,
  ): Promise<McpSettingsStatus> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/mcp/import-chatlog`,
      input ?? {},
      signal,
    );
  }

  getKeywordPushConfig(
    accountId: string,
    signal?: AbortSignal,
  ): Promise<{ config: KeywordPushConfig; chatlogHasHook: boolean }> {
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/keyword-push/config`,
      undefined,
      signal,
    );
  }

  saveKeywordPushConfig(
    accountId: string,
    config: KeywordPushConfig,
    signal?: AbortSignal,
  ): Promise<{ config: KeywordPushConfig }> {
    return this.request(
      "PUT",
      `/v1/accounts/${encodeURIComponent(accountId)}/keyword-push/config`,
      config,
      signal,
    );
  }

  importKeywordPushFromChatlog(
    accountId: string,
    input?: { chatlogAccount?: string },
    signal?: AbortSignal,
  ): Promise<{ config: KeywordPushConfig; importedFrom: string }> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/keyword-push/import-chatlog`,
      input ?? {},
      signal,
    );
  }

  testKeywordPush(
    accountId: string,
    signal?: AbortSignal,
  ): Promise<{ results: KeywordPushTestResult[] }> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/keyword-push/test`,
      {},
      signal,
    );
  }

  listKeywordPushLogs(
    accountId: string,
    limit = 50,
    signal?: AbortSignal,
  ): Promise<{ items: KeywordPushLog[] }> {
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/keyword-push/logs?limit=${limit}`,
      undefined,
      signal,
    );
  }

  getScheduledSummaries(
    accountId: string,
    limit = 30,
    signal?: AbortSignal,
  ): Promise<ScheduledSummariesResponse> {
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries?limit=${limit}`,
      undefined,
      signal,
    );
  }

  saveSummaryLlmConfig(
    accountId: string,
    config: { baseUrl: string; model: string; apiKey?: string },
    signal?: AbortSignal,
  ): Promise<{ llm: SummaryLlmConfig }> {
    return this.request(
      "PUT",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/llm`,
      config,
      signal,
    );
  }

  testSummaryLlm(
    accountId: string,
    input?: { baseUrl?: string; model?: string; apiKey?: string },
    signal?: AbortSignal,
  ): Promise<SummaryLlmTestResult> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/llm/test`,
      input,
      signal,
    );
  }

  listSummaryJobs(
    accountId: string,
    params?: SummaryJobFilters & { query?: string; limit?: number },
    signal?: AbortSignal,
  ): Promise<{ items: ScheduledSummaryJob[] }> {
    return this.request(
      "GET",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/jobs${summaryHistorySuffix(params)}`,
      undefined,
      signal,
    );
  }

  upsertSummaryRule(
    accountId: string,
    rule: ScheduledSummaryRule,
    signal?: AbortSignal,
  ): Promise<{ rule: ScheduledSummaryRule }> {
    return this.request(
      "PUT",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/rules`,
      rule,
      signal,
    );
  }

  deleteSummaryRule(
    accountId: string,
    ruleId: string,
    signal?: AbortSignal,
  ): Promise<{ deleted: boolean }> {
    return this.request(
      "DELETE",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/rules/${encodeURIComponent(ruleId)}`,
      undefined,
      signal,
    );
  }

  runSummaryRule(
    accountId: string,
    ruleId: string,
    input?: SummarySendOptions & { preview?: boolean; sendNow?: boolean },
    signal?: AbortSignal,
  ): Promise<{ job: ScheduledSummaryJob }> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/rules/${encodeURIComponent(ruleId)}/run`,
      input ?? { preview: true, sendNow: false },
      signal,
    );
  }

  sendSummaryJob(
    accountId: string,
    jobId: string,
    signal?: AbortSignal,
  ): Promise<{ job: ScheduledSummaryJob }>;
  sendSummaryJob(
    accountId: string,
    jobId: string,
    input?: SummarySendOptions,
    signal?: AbortSignal,
  ): Promise<{ job: ScheduledSummaryJob }>;
  sendSummaryJob(
    accountId: string,
    jobId: string,
    input?: SummarySendOptions | AbortSignal,
    signal?: AbortSignal,
  ): Promise<{ job: ScheduledSummaryJob }> {
    const isSignal = input && "aborted" in input;
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/jobs/${encodeURIComponent(jobId)}/send`,
      isSignal ? undefined : input,
      isSignal ? input : signal,
    );
  }

  deleteSummaryJob(
    accountId: string,
    jobId: string,
    signal?: AbortSignal,
  ): Promise<{ deleted: boolean }> {
    return this.request(
      "DELETE",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/jobs/${encodeURIComponent(jobId)}`,
      undefined,
      signal,
    );
  }

  clearSummaryJobs(
    accountId: string,
    params?: SummaryJobFilters,
    signal?: AbortSignal,
  ): Promise<{ deletedCount: number }> {
    return this.request(
      "DELETE",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/jobs${summaryHistorySuffix(params)}`,
      undefined,
      signal,
    );
  }

  importSummaryFromChatlog(
    accountId: string,
    input?: { chatlogAccount?: string },
    signal?: AbortSignal,
  ): Promise<{
    imported: boolean;
    importedApiKey: boolean;
    matchedAccount?: string | null;
  }> {
    return this.request(
      "POST",
      `/v1/accounts/${encodeURIComponent(accountId)}/scheduled-summaries/import-chatlog`,
      input ?? {},
      signal,
    );
  }
}

function summaryHistorySuffix(
  input?: SummaryJobFilters & { query?: string; limit?: number },
): string {
  const params = new URLSearchParams();
  if (input?.ruleId !== undefined) params.set("ruleId", input.ruleId);
  if (input?.deliveryStatus !== undefined) params.set("deliveryStatus", input.deliveryStatus);
  if (input?.query !== undefined) params.set("query", input.query);
  if (input?.limit !== undefined) params.set("limit", String(input.limit));
  const query = params.toString();
  return query ? `?${query}` : "";
}

export interface McpTestStep {
  name: string;
  ok: boolean;
  detail?: string;
}

export interface McpTestResult {
  ok: boolean;
  target: "local" | "remote";
  endpoint: string;
  latencyMs: number;
  httpStatus?: number;
  protocolVersion: string | null;
  serverName?: string;
  serverVersion?: string;
  toolCount: number;
  writesEnabled: boolean;
  steps: McpTestStep[];
  error?: string;
}

export interface SummaryLlmTestResult {
  ok: boolean;
  latencyMs: number;
  endpoint: string;
  model: string;
  replyPreview?: string;
  error?: string;
}

export interface SummaryJobFilters {
  ruleId?: string;
  deliveryStatus?: string;
}

export interface SummarySendOptions {
  recipients?: string[];
  isTest?: boolean;
}

export interface McpToolInfo {
  name: string;
  description: string;
}

export interface McpSettingsStatus {
  accountId: string;
  enabled: boolean;
  writesEnabled: boolean;
  localToken: string;
  localEndpoint: string;
  remoteEnabled: boolean;
  remoteToken: string;
  remoteOrigin: string;
  remoteEndpoint: string;
  chatlogRemoteOrigin?: string | null;
  tools: McpToolInfo[];
  updatedAt: string;
}

export interface KeywordPushConfig {
  paused: boolean;
  keywords: string;
  keywordMode: string;
  notifyMode: string;
  nativeTargets: string;
  postUrl: string;
  beforeCount: number;
  afterCount: number;
  forwardAll: boolean;
  forwardContacts: string;
  forwardChatrooms: string;
  effectiveAt: number;
  updatedAt: string;
}

export interface KeywordPushLog {
  id: number;
  threadId: string;
  serverId: string;
  senderId?: string | null;
  matchedKeyword: string;
  channel: string;
  target: string;
  status: string;
  error?: string | null;
  bodyPreview: string;
  createdAt: string;
}

export interface KeywordPushTestResult {
  channel: string;
  target: string;
  ok: boolean;
  error?: string | null;
}

export interface SummaryLlmConfig {
  baseUrl: string;
  model: string;
  apiKeySet: boolean;
  updatedAt: string;
}

export interface ScheduledSummaryRule {
  id: string;
  name: string;
  enabled: boolean;
  timezone: string;
  schedule: string;
  timeHhmm: string;
  weekday: number;
  hours: number;
  windowKind: string;
  autoSend: boolean;
  sources: string[];
  recipients: string[];
  focus: string;
  combined: boolean;
  nextAt: number;
  updatedAt: string;
}

export interface ScheduledSummaryDelivery {
  id: number;
  jobId: string;
  ruleId: string;
  ruleName: string;
  recipientId: string;
  status: string;
  error?: string | null;
  isTest: boolean;
  sentAt: number;
  createdAt: string;
}

export interface ScheduledSummaryJob {
  id: string;
  ruleId: string;
  ruleName: string;
  state: string;
  preview: boolean;
  windowStart: number;
  windowEnd: number;
  messageCount: number;
  summaryText: string;
  summaryJson?: unknown | null;
  deliveryStatus: string;
  error?: string | null;
  createdAt: number;
  updatedAt: string;
  deliveries?: ScheduledSummaryDelivery[];
}

export interface ScheduledSummariesResponse {
  llm: SummaryLlmConfig;
  rules: ScheduledSummaryRule[];
  jobs: ScheduledSummaryJob[];
  chatlogHasDeepseekKey?: boolean;
}

