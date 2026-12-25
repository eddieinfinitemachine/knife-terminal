import fs from "node:fs";
import { DatabaseSync } from "node:sqlite";

/**
 * Opens an external SQLite database (e.g. Agy conversation_summaries.db or Codex state_5.sqlite)
 * safely for read-only inspection WITHOUT blinding Chief to live WAL writes.
 *
 * Matches Knife's `AgyTitles.swift`:
 * 1. First attempt normal read-only open + short busy_timeout so live `-wal` frames are read.
 * 2. Fall back to `?immutable=1` ONLY if normal open fails AND no non-empty `-wal` exists.
 */
export function openExternalSqliteReadOnly(dbPath: string): DatabaseSync | null {
  if (!fs.existsSync(dbPath)) return null;

  try {
    const db = new DatabaseSync(dbPath, { readOnly: true });
    try {
      db.exec("PRAGMA busy_timeout = 1000");
    } catch {
      // Some read-only opens reject PRAGMA busy_timeout; ignore
    }
    return db;
  } catch {
    // Only use immutable=1 when no live WAL data would be silently skipped
    const walPath = `${dbPath}-wal`;
    let hasLiveWal = false;
    try {
      hasLiveWal = fs.existsSync(walPath) && fs.statSync(walPath).size > 0;
    } catch {
      hasLiveWal = false;
    }
    if (hasLiveWal) return null;

    try {
      const encoded = encodeURI(dbPath).replace(/\?/g, "%3F").replace(/#/g, "%23");
      return new DatabaseSync(`file:${encoded}?immutable=1`, { readOnly: true });
    } catch {
      return null;
    }
  }
}

export function readFileTail(filePath: string, maxBytes = 65_536): { text: string; size: number } | null {
  try {
    const st = fs.statSync(filePath);
    const size = st.size;
    if (size === 0) return { text: "", size: 0 };
    const start = Math.max(0, size - maxBytes);
    const len = size - start;
    const fd = fs.openSync(filePath, "r");
    try {
      const buf = Buffer.allocUnsafe(len);
      fs.readSync(fd, buf, 0, len, start);
      return { text: buf.toString("utf8"), size };
    } finally {
      fs.closeSync(fd);
    }
  } catch {
    return null;
  }
}
