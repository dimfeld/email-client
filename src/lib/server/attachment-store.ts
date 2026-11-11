import type { DatabaseSync } from 'node:sqlite';
import { mkdirSync, renameSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { randomUUID } from 'node:crypto';
import type { EmailAttachment, IncomingAttachment } from './types';

export const attachmentSchema = `
CREATE TABLE IF NOT EXISTS email_attachments (
  id INTEGER PRIMARY KEY,
  email_id INTEGER NOT NULL REFERENCES emails(id) ON DELETE CASCADE,
  part_id TEXT NOT NULL,
  filename TEXT NOT NULL,
  mime_type TEXT NOT NULL,
  size INTEGER NOT NULL DEFAULT 0,
  content_id TEXT,
  inline INTEGER NOT NULL DEFAULT 0 CHECK (inline IN (0, 1)),
  gmail_attachment_id TEXT,
  storage_path TEXT,
  stored_size INTEGER,
  stored_at TEXT,
  removed_at TEXT,
  download_attempts INTEGER NOT NULL DEFAULT 0,
  download_error TEXT,
  next_attempt_at INTEGER NOT NULL DEFAULT 0,
  auto_download INTEGER NOT NULL DEFAULT 1 CHECK (auto_download IN (0, 1)),
  created_at TEXT NOT NULL,
  UNIQUE(email_id, part_id)
);

CREATE INDEX IF NOT EXISTS idx_email_attachments_pending
ON email_attachments(next_attempt_at) WHERE storage_path IS NULL AND removed_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_email_attachments_stored_size
ON email_attachments(stored_size) WHERE storage_path IS NOT NULL;
`;

/** The worker stops automatic downloads of an attachment after this many failures. */
export const MAX_ATTACHMENT_DOWNLOAD_ATTEMPTS = 5;

export function migrateAttachmentSchema(database: DatabaseSync): void {
  database.exec(attachmentSchema);
  const attachmentColumns = database.prepare('PRAGMA table_info(email_attachments)').all() as {
    name: string;
  }[];
  // 0 when the worker does not download the file. A person can still open it from the thread.
  if (!attachmentColumns.some((column) => column.name === 'auto_download'))
    database.exec(
      'ALTER TABLE email_attachments ADD COLUMN auto_download INTEGER NOT NULL DEFAULT 1 CHECK (auto_download IN (0, 1))'
    );
  const emailColumns = database.prepare('PRAGMA table_info(emails)').all() as { name: string }[];
  // 1 when the stored attachment rows come from the full MIME structure of the message.
  if (!emailColumns.some((column) => column.name === 'attachments_indexed'))
    database.exec('ALTER TABLE emails ADD COLUMN attachments_indexed INTEGER NOT NULL DEFAULT 0');
  const accountColumns = database.prepare('PRAGMA table_info(accounts)').all() as {
    name: string;
  }[];
  if (!accountColumns.some((column) => column.name === 'attachments_scanned_at'))
    database.exec('ALTER TABLE accounts ADD COLUMN attachments_scanned_at TEXT');
}

/** The directory for attachment files. The default is `attachments` next to the database. */
export function attachmentStorageRoot(): string {
  if (process.env.ATTACHMENTS_PATH) return resolve(process.env.ATTACHMENTS_PATH);
  return join(
    dirname(resolve(process.env.DATABASE_PATH ?? 'data/email-check.sqlite')),
    'attachments'
  );
}

export function attachmentStoragePath(id: number): string {
  return join((id % 256).toString(16).padStart(2, '0'), String(id));
}

export function attachmentFilePath(storagePath: string): string {
  return join(attachmentStorageRoot(), storagePath);
}

/** Writes the file to a temporary name first, so that a crash cannot leave a partial file. */
export function writeAttachmentFile(id: number, content: Buffer): string {
  const storagePath = attachmentStoragePath(id);
  const path = attachmentFilePath(storagePath);
  mkdirSync(dirname(path), { recursive: true });
  const temporary = `${path}.${randomUUID()}.tmp`;
  writeFileSync(temporary, content);
  renameSync(temporary, path);
  return storagePath;
}

export function deleteAttachmentFile(storagePath: string): void {
  rmSync(attachmentFilePath(storagePath), { force: true });
}

export function markAttachmentStored(
  database: DatabaseSync,
  id: number,
  storagePath: string,
  size: number
): void {
  database
    .prepare(
      `UPDATE email_attachments SET storage_path = ?, stored_size = ?, stored_at = ?,
       download_error = NULL WHERE id = ?`
    )
    .run(storagePath, size, new Date().toISOString(), id);
}

type PendingInlineData = { id: number; data: string };

/**
 * Saves the attachment parts of one email. It runs in the transaction of `upsertEmails`.
 * It returns the small parts whose content came with the message, and the files of parts that
 * the message no longer has. The caller writes and deletes the files after the commit.
 */
export function saveAttachmentMetadata(
  database: DatabaseSync,
  emailId: number,
  attachments: IncomingAttachment[],
  options: { autoDownload?: boolean } = {}
): { inline: PendingInlineData[]; removedFiles: string[] } {
  const autoDownload = options.autoDownload ?? true;
  const now = new Date().toISOString();
  const existing = database
    .prepare(
      'SELECT id, part_id, storage_path, removed_at FROM email_attachments WHERE email_id = ?'
    )
    .all(emailId) as {
    id: number;
    part_id: string;
    storage_path: string | null;
    removed_at: string | null;
  }[];
  const byPart = new Map(existing.map((row) => [row.part_id, row]));
  const insert = database.prepare(`
    INSERT INTO email_attachments (
      email_id, part_id, filename, mime_type, size, content_id, inline, gmail_attachment_id,
      auto_download, created_at
    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(email_id, part_id) DO UPDATE SET
      filename = excluded.filename,
      mime_type = excluded.mime_type,
      size = excluded.size,
      content_id = excluded.content_id,
      inline = excluded.inline,
      gmail_attachment_id = excluded.gmail_attachment_id,
      -- A later source that downloads attachments does not lose to the historical import.
      auto_download = max(email_attachments.auto_download, excluded.auto_download)
    RETURNING id
  `);
  const inline: PendingInlineData[] = [];
  const parts = new Set<string>();
  for (const attachment of attachments) {
    if (parts.has(attachment.partId)) continue;
    parts.add(attachment.partId);
    const row = insert.get(
      emailId,
      attachment.partId,
      attachment.filename,
      attachment.mimeType,
      attachment.size,
      attachment.contentId ?? null,
      attachment.inline ? 1 : 0,
      attachment.gmailAttachmentId ?? null,
      autoDownload ? 1 : 0,
      now
    ) as { id: number };
    const prior = byPart.get(attachment.partId);
    if (attachment.data !== undefined && !prior?.storage_path && !prior?.removed_at)
      inline.push({ id: row.id, data: attachment.data });
  }
  const removedFiles: string[] = [];
  const remove = database.prepare('DELETE FROM email_attachments WHERE id = ?');
  for (const row of existing) {
    if (parts.has(row.part_id)) continue;
    remove.run(row.id);
    if (row.storage_path) removedFiles.push(row.storage_path);
  }
  database.prepare('UPDATE emails SET attachments_indexed = 1 WHERE id = ?').run(emailId);
  return { inline, removedFiles };
}

/** Writes the content that came with the message. A failure leaves the part for the worker. */
export function writeInlineAttachments(database: DatabaseSync, pending: PendingInlineData[]) {
  for (const item of pending) {
    try {
      const content = Buffer.from(item.data, 'base64url');
      markAttachmentStored(
        database,
        item.id,
        writeAttachmentFile(item.id, content),
        content.length
      );
    } catch (error) {
      console.error('Could not save an attachment file.', { id: item.id, error });
    }
  }
}

export function attachmentStatus(row: Record<string, unknown>): EmailAttachment['status'] {
  if (row.storage_path !== null) return 'stored';
  if (row.removed_at !== null) return 'removed';
  if (!row.auto_download) return 'remote';
  if (Number(row.download_attempts) >= MAX_ATTACHMENT_DOWNLOAD_ATTEMPTS) return 'failed';
  return 'pending';
}

function attachmentFromRow(row: Record<string, unknown>): EmailAttachment {
  return {
    id: Number(row.id),
    filename: String(row.filename),
    mimeType: String(row.mime_type),
    size: Number(row.stored_size ?? row.size),
    contentId: row.content_id === null ? null : String(row.content_id),
    inline: Boolean(row.inline),
    status: attachmentStatus(row),
    error: row.download_error === null ? null : String(row.download_error),
  };
}

export function listAttachmentsForEmails(
  database: DatabaseSync,
  emailIds: number[]
): Map<number, EmailAttachment[]> {
  const result = new Map<number, EmailAttachment[]>();
  if (emailIds.length === 0) return result;
  const rows = database
    .prepare(
      `SELECT * FROM email_attachments WHERE email_id IN (SELECT value FROM json_each(?))
       ORDER BY email_id, id`
    )
    .all(JSON.stringify(emailIds)) as Record<string, unknown>[];
  for (const row of rows) {
    const emailId = Number(row.email_id);
    let list = result.get(emailId);
    if (!list) result.set(emailId, (list = []));
    list.push(attachmentFromRow(row));
  }
  return result;
}

export type AttachmentRecord = EmailAttachment & {
  emailId: number;
  partId: string;
  gmailAttachmentId: string | null;
  storagePath: string | null;
  accountEmail: string;
  gmailId: string;
};

export function getAttachmentRecord(database: DatabaseSync, id: number): AttachmentRecord | null {
  const row = database
    .prepare(
      `SELECT a.*, e.account_email, e.gmail_id FROM email_attachments a
       JOIN emails e ON e.id = a.email_id WHERE a.id = ?`
    )
    .get(id) as Record<string, unknown> | undefined;
  if (!row) return null;
  return {
    ...attachmentFromRow(row),
    emailId: Number(row.email_id),
    partId: String(row.part_id),
    gmailAttachmentId: row.gmail_attachment_id === null ? null : String(row.gmail_attachment_id),
    storagePath: row.storage_path === null ? null : String(row.storage_path),
    accountEmail: String(row.account_email),
    gmailId: String(row.gmail_id),
  };
}

export type AttachmentSort = 'size' | 'date';
export type AttachmentFilter = {
  account?: string;
  status?: EmailAttachment['status'] | 'all';
  sort?: AttachmentSort;
  /** For `date`, ascending lists the oldest first. For `size`, descending lists the largest first. */
  direction?: 'asc' | 'desc';
  limit?: number;
  offset?: number;
};

export type ManagedAttachment = EmailAttachment & {
  emailId: number;
  accountEmail: string;
  subject: string;
  fromAddress: string;
  messageDate: string | null;
  sortTime: number;
  storedAt: string | null;
  removedAt: string | null;
  emailDeleted: boolean;
};

function statusCondition(status: AttachmentFilter['status']): string {
  switch (status) {
    case 'stored':
      return 'a.storage_path IS NOT NULL';
    case 'removed':
      return 'a.storage_path IS NULL AND a.removed_at IS NOT NULL';
    case 'remote':
      return 'a.storage_path IS NULL AND a.removed_at IS NULL AND a.auto_download = 0';
    case 'failed':
      return `a.storage_path IS NULL AND a.removed_at IS NULL AND a.auto_download = 1 AND a.download_attempts >= ${MAX_ATTACHMENT_DOWNLOAD_ATTEMPTS}`;
    case 'pending':
      return `a.storage_path IS NULL AND a.removed_at IS NULL AND a.auto_download = 1 AND a.download_attempts < ${MAX_ATTACHMENT_DOWNLOAD_ATTEMPTS}`;
    default:
      return '1';
  }
}

export function listManagedAttachments(
  database: DatabaseSync,
  filter: AttachmentFilter = {}
): { attachments: ManagedAttachment[]; total: number } {
  const where = [statusCondition(filter.status ?? 'stored')];
  const params: (string | number)[] = [];
  if (filter.account) {
    where.push('e.account_email = ?');
    params.push(filter.account);
  }
  const direction = filter.direction === 'asc' ? 'ASC' : 'DESC';
  const order =
    filter.sort === 'date'
      ? `e.sort_time ${direction}, a.id ${direction}`
      : `coalesce(a.stored_size, a.size) ${direction}, a.id ${direction}`;
  const from = `FROM email_attachments a JOIN emails e ON e.id = a.email_id WHERE ${where.join(' AND ')}`;
  const total = (
    database.prepare(`SELECT count(*) AS count ${from}`).get(...params) as { count: number }
  ).count;
  const rows = database
    .prepare(
      `SELECT a.*, e.account_email, e.subject, e.from_address, e.message_date, e.sort_time,
       e.deleted_at AS email_deleted_at ${from} ORDER BY ${order} LIMIT ? OFFSET ?`
    )
    .all(...params, filter.limit ?? 100, filter.offset ?? 0) as Record<string, unknown>[];
  return {
    total,
    attachments: rows.map((row) => ({
      ...attachmentFromRow(row),
      emailId: Number(row.email_id),
      accountEmail: String(row.account_email),
      subject: String(row.subject),
      fromAddress: String(row.from_address),
      messageDate: row.message_date === null ? null : String(row.message_date),
      sortTime: Number(row.sort_time),
      storedAt: row.stored_at === null ? null : String(row.stored_at),
      removedAt: row.removed_at === null ? null : String(row.removed_at),
      emailDeleted: row.email_deleted_at !== null,
    })),
  };
}

export type AttachmentStorageStats = {
  stored: { count: number; bytes: number };
  pending: { count: number; bytes: number };
  remote: { count: number; bytes: number };
  removed: { count: number; bytes: number };
  failed: { count: number; bytes: number };
};

export function getAttachmentStorageStats(
  database: DatabaseSync,
  account?: string
): AttachmentStorageStats {
  const stats = {} as AttachmentStorageStats;
  for (const status of ['stored', 'pending', 'remote', 'removed', 'failed'] as const) {
    const row = database
      .prepare(
        `SELECT count(*) AS count, coalesce(sum(coalesce(a.stored_size, a.size)), 0) AS bytes
         FROM email_attachments a JOIN emails e ON e.id = a.email_id
         WHERE ${statusCondition(status)}${account ? ' AND e.account_email = ?' : ''}`
      )
      .get(...(account ? [account] : [])) as { count: number; bytes: number };
    stats[status] = { count: row.count, bytes: row.bytes };
  }
  return stats;
}

/**
 * Deletes the local files. The rows stay, so the thread still lists the attachments, and the
 * worker does not download them again.
 */
export function removeStoredAttachments(
  database: DatabaseSync,
  ids: number[]
): { count: number; bytes: number } {
  if (ids.length === 0) return { count: 0, bytes: 0 };
  const rows = database
    .prepare(
      `SELECT id, storage_path, stored_size FROM email_attachments
       WHERE id IN (SELECT value FROM json_each(?)) AND removed_at IS NULL`
    )
    .all(JSON.stringify(ids)) as {
    id: number;
    storage_path: string | null;
    stored_size: number | null;
  }[];
  const now = new Date().toISOString();
  const update = database.prepare(
    `UPDATE email_attachments SET removed_at = ?, storage_path = NULL, stored_size = NULL,
     stored_at = NULL WHERE id = ?`
  );
  database.exec('BEGIN IMMEDIATE');
  try {
    for (const row of rows) update.run(now, row.id);
    database.exec('COMMIT');
  } catch (error) {
    database.exec('ROLLBACK');
    throw error;
  }
  let bytes = 0;
  for (const row of rows) {
    if (!row.storage_path) continue;
    deleteAttachmentFile(row.storage_path);
    bytes += row.stored_size ?? 0;
  }
  return { count: rows.length, bytes };
}

/** Lets the worker download removed, failed, and not downloaded attachments. */
export function restoreAttachments(database: DatabaseSync, ids: number[]): number {
  if (ids.length === 0) return 0;
  return Number(
    database
      .prepare(
        `UPDATE email_attachments SET removed_at = NULL, auto_download = 1, download_attempts = 0,
         download_error = NULL, next_attempt_at = 0 WHERE id IN (SELECT value FROM json_each(?)) AND storage_path IS NULL`
      )
      .run(JSON.stringify(ids)).changes
  );
}

/** The stored attachments of messages with a date before `before` (milliseconds). */
export function storedAttachmentIdsBefore(
  database: DatabaseSync,
  before: number,
  account?: string
): { ids: number[]; bytes: number } {
  const rows = database
    .prepare(
      `SELECT a.id, a.stored_size FROM email_attachments a JOIN emails e ON e.id = a.email_id
       WHERE a.storage_path IS NOT NULL AND e.sort_time < ?${account ? ' AND e.account_email = ?' : ''}`
    )
    .all(...(account ? [before, account] : [before])) as { id: number; stored_size: number }[];
  return {
    ids: rows.map((row) => row.id),
    bytes: rows.reduce((sum, row) => sum + row.stored_size, 0),
  };
}

/**
 * The largest stored attachments to remove so that the stored total is at most `targetBytes`.
 * With an account, the target applies to the stored files of that account.
 */
export function largestAttachmentIdsOver(
  database: DatabaseSync,
  targetBytes: number,
  account?: string
): { ids: number[]; bytes: number } {
  const rows = database
    .prepare(
      `SELECT a.id, a.stored_size FROM email_attachments a JOIN emails e ON e.id = a.email_id
       WHERE a.storage_path IS NOT NULL${account ? ' AND e.account_email = ?' : ''}
       ORDER BY a.stored_size DESC, e.sort_time ASC`
    )
    .all(...(account ? [account] : [])) as { id: number; stored_size: number }[];
  let total = rows.reduce((sum, row) => sum + row.stored_size, 0);
  const ids: number[] = [];
  let bytes = 0;
  for (const row of rows) {
    if (total <= targetBytes) break;
    ids.push(row.id);
    bytes += row.stored_size;
    total -= row.stored_size;
  }
  return { ids, bytes };
}
