import type { WcdbKeyReadiness, WcdbSyncStatus } from "@agent-wechat/shared";

export function wcdbReadinessSteps(
  readiness: WcdbKeyReadiness | null,
  status: Pick<WcdbSyncStatus, "configured" | "running"> | null,
) {
  const db = readiness?.databaseKey;
  const image = readiness?.imageKey;
  const done = [
    Boolean(readiness?.dataDir),
    Boolean(db?.present && db.verifiedDatabases > 0 &&
      (db.totalDatabases === 0 || db.verifiedDatabases === db.totalDatabases)),
    Boolean(image?.present && image.verified),
    Boolean(status?.configured && status.running),
  ];
  const firstIncomplete = done.indexOf(false);
  return done.map((complete, index) => complete ? "done" :
    index === firstIncomplete || (index === 2 && image?.present && !image.templateAvailable)
      ? "active" : "pending");
}

/** Empty means automatic detection; null means an invalid override. */
export function parseWcdbXorKey(input: string): number | undefined | null {
  const text = input.trim();
  if (!text) return undefined;
  if (!/^(?:[0-9]+|0x[0-9a-f]{1,2})$/i.test(text)) return null;
  const value = Number(text);
  return value <= 255 ? value : null;
}
