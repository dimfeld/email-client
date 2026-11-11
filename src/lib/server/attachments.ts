import type { DatabaseSync } from 'node:sqlite';
import { existsSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import {
  attachmentFilePath,
  attachmentStorageRoot,
  getAttachmentRecord,
  markAttachmentStored,
  MAX_ATTACHMENT_DOWNLOAD_ATTEMPTS,
  saveAttachmentMetadata,
  writeAttachmentFile,
  writeInlineAttachments,
  type AttachmentRecord,
} from './attachment-store';
import { getDatabase, listAccounts } from './db';
import {
  gmailAttachmentParts,
  googleApiRequest,
  GoogleApiError,
  isGoogleRateLimitError,
  listGmailMessageIds,
  type GmailPart,
  type GoogleAccount,
} from './google-api';
import { publishStateChange, subscribeStateChanges } from './state-events';

export class AttachmentUnavailableError extends Error {}

type Request = typeof googleApiRequest;
type ListIds = typeof listGmailMessageIds;

const gmailMessageUrl = (gmailId: string) =>
  `https://gmail.googleapis.com/gmail/v1/users/me/messages/${encodeURIComponent(gmailId)}`;

function accountFor(database: DatabaseSync, email: string): GoogleAccount {
  const account = listAccounts(database).find((item) => item.email === email);
  if (!account?.refreshToken)
    throw new AttachmentUnavailableError(`${email} is not connected to Google.`);
  return account;
}

async function fetchMessageParts(
  account: GoogleAccount,
  gmailId: string,
  request: Request
): Promise<GmailPart> {
  const message = await request<{ payload?: GmailPart }>(account, gmailMessageUrl(gmailId), {
    params: { format: 'full' },
  });
  return message.payload ?? {};
}

/**
 * Downloads the content from Gmail. Gmail attachment IDs can change when Gmail returns the
 * message again, so a rejected ID causes one new read of the message to get the current ID.
 */
export async function downloadAttachmentContent(
  database: DatabaseSync,
  record: AttachmentRecord,
  request: Request = googleApiRequest
): Promise<Buffer> {
  const account = accountFor(database, record.accountEmail);
  const fetchById = async (attachmentId: string) => {
    const result = await request<{ data?: string }>(
      account,
      `${gmailMessageUrl(record.gmailId)}/attachments/${encodeURIComponent(attachmentId)}`
    );
    return Buffer.from(result.data ?? '', 'base64url');
  };
  if (record.gmailAttachmentId) {
    try {
      return await fetchById(record.gmailAttachmentId);
    } catch (error) {
      if (!(error instanceof GoogleApiError) || (error.status !== 400 && error.status !== 404))
        throw error;
    }
  }
  let payload: GmailPart;
  try {
    payload = await fetchMessageParts(account, record.gmailId, request);
  } catch (error) {
    if (error instanceof GoogleApiError && error.status === 404)
      throw new AttachmentUnavailableError('Gmail no longer has this message.');
    throw error;
  }
  const part = gmailAttachmentParts(payload).find((item) => item.partId === record.partId);
  if (!part) throw new AttachmentUnavailableError('Gmail no longer has this attachment.');
  if (part.data !== undefined) return Buffer.from(part.data, 'base64url');
  if (!part.gmailAttachmentId)
    throw new AttachmentUnavailableError('Gmail no longer has this attachment.');
  database
    .prepare('UPDATE email_attachments SET gmail_attachment_id = ? WHERE id = ?')
    .run(part.gmailAttachmentId, record.id);
  return fetchById(part.gmailAttachmentId);
}

export async function storeAttachment(
  database: DatabaseSync,
  id: number,
  request: Request = googleApiRequest
): Promise<Buffer> {
  const record = getAttachmentRecord(database, id);
  if (!record) throw new AttachmentUnavailableError('The attachment does not exist.');
  const content = await downloadAttachmentContent(database, record, request);
  markAttachmentStored(database, id, writeAttachmentFile(id, content), content.length);
  publishStateChange('attachments');
  return content;
}

/**
 * Returns the content of an attachment for the browser. A stored file is read from disk.
 * Otherwise the content comes from Gmail. It is stored, unless a person removed the local copy.
 */
export async function readAttachmentContent(
  database: DatabaseSync,
  record: AttachmentRecord,
  request: Request = googleApiRequest
): Promise<Buffer> {
  if (record.storagePath) {
    const path = attachmentFilePath(record.storagePath);
    if (existsSync(path)) return readFileSync(path);
    database
      .prepare(
        'UPDATE email_attachments SET storage_path = NULL, stored_size = NULL, stored_at = NULL WHERE id = ?'
      )
      .run(record.id);
  }
  if (record.status === 'removed') return downloadAttachmentContent(database, record, request);
  return storeAttachment(database, record.id, request);
}

/** The MIME structure of messages that were stored before attachment support. */
export async function scanAccountAttachments(
  database: DatabaseSync,
  account: GoogleAccount,
  options: { request?: Request; listIds?: ListIds; now?: Date } = {}
): Promise<number> {
  const request = options.request ?? googleApiRequest;
  const now = options.now ?? new Date();
  const scanned = database
    .prepare('SELECT attachments_scanned_at FROM accounts WHERE email = ?')
    .get(account.email) as { attachments_scanned_at: string | null } | undefined;
  const since = scanned?.attachments_scanned_at
    ? Date.parse(scanned.attachments_scanned_at) - 2 * 24 * 60 * 60 * 1000
    : null;
  const query =
    since === null ? 'has:attachment' : `has:attachment after:${Math.floor(since / 1000)}`;
  const ids = await (options.listIds ?? listGmailMessageIds)(account, query);
  // Messages from the historical import do not download their attachments automatically.
  const lookup = database.prepare(
    `SELECT e.id, EXISTS (
       SELECT 1 FROM historical_backfill_messages m JOIN historical_backfills b ON b.id = m.job_id
       WHERE b.account_email = e.account_email AND m.gmail_id = e.gmail_id
     ) AS historical
     FROM emails e WHERE e.account_email = ? AND e.gmail_id = ? AND e.attachments_indexed = 0`
  );
  let indexed = 0;
  for (const gmailId of ids) {
    const row = lookup.get(account.email, gmailId) as
      | { id: number; historical: number }
      | undefined;
    if (!row) continue;
    let payload: GmailPart;
    try {
      payload = await fetchMessageParts(account, gmailId, request);
    } catch (error) {
      if (error instanceof GoogleApiError && error.status === 404) continue;
      throw error;
    }
    database.exec('BEGIN IMMEDIATE');
    let saved: ReturnType<typeof saveAttachmentMetadata>;
    try {
      saved = saveAttachmentMetadata(database, row.id, gmailAttachmentParts(payload), {
        autoDownload: !row.historical,
      });
      database.exec('COMMIT');
    } catch (error) {
      database.exec('ROLLBACK');
      throw error;
    }
    writeInlineAttachments(database, saved.inline);
    indexed += 1;
    if (indexed % 25 === 0) publishStateChange('attachments');
  }
  database
    .prepare('UPDATE accounts SET attachments_scanned_at = ? WHERE email = ?')
    .run(now.toISOString(), account.email);
  if (indexed > 0) publishStateChange('attachments');
  return indexed;
}

/** Deletes files that no attachment row refers to, such as files of a removed account. */
export function removeOrphanAttachmentFiles(database: DatabaseSync): number {
  const root = attachmentStorageRoot();
  if (!existsSync(root)) return 0;
  const known = new Set(
    (
      database
        .prepare('SELECT storage_path FROM email_attachments WHERE storage_path IS NOT NULL')
        .all() as { storage_path: string }[]
    ).map((row) => join(root, row.storage_path))
  );
  let removed = 0;
  for (const directory of readdirSync(root, { withFileTypes: true })) {
    if (!directory.isDirectory() || !/^[0-9a-f]{2}$/.test(directory.name)) continue;
    const path = join(root, directory.name);
    for (const file of readdirSync(path)) {
      const filePath = join(path, file);
      if (known.has(filePath)) continue;
      rmSync(filePath, { force: true });
      removed += 1;
    }
  }
  return removed;
}

const BATCH_SIZE = 20;
const IDLE_DELAY_MS = 10 * 60 * 1000;
const RATE_LIMIT_DELAY_MS = 60 * 1000;
const SCAN_INTERVAL_MS = 6 * 60 * 60 * 1000;

type WorkerDependencies = {
  request?: Request;
  listIds?: ListIds;
  now?: () => number;
};

/** Downloads one batch. Returns true when more attachments wait for download now. */
export async function downloadPendingAttachments(
  database: DatabaseSync,
  dependencies: WorkerDependencies & { blockedAccounts?: Map<string, number> } = {}
): Promise<boolean> {
  const now = dependencies.now?.() ?? Date.now();
  const blocked = dependencies.blockedAccounts ?? new Map<string, number>();
  const rows = database
    .prepare(
      `SELECT a.id, a.download_attempts, e.account_email FROM email_attachments a
       JOIN emails e ON e.id = a.email_id
       JOIN accounts ac ON ac.email = e.account_email
       WHERE a.storage_path IS NULL AND a.removed_at IS NULL AND a.auto_download = 1
       AND a.download_attempts < ? AND a.next_attempt_at <= ? AND e.deleted_at IS NULL AND ac.google_refresh_token IS NOT NULL
       ORDER BY e.sort_time DESC, a.id LIMIT ?`
    )
    .all(MAX_ATTACHMENT_DOWNLOAD_ATTEMPTS, now, BATCH_SIZE) as {
    id: number;
    download_attempts: number;
    account_email: string;
  }[];
  let attempted = 0;
  for (const row of rows) {
    if ((blocked.get(row.account_email) ?? 0) > now) continue;
    attempted += 1;
    try {
      await storeAttachment(database, row.id, dependencies.request);
    } catch (error) {
      if (isGoogleRateLimitError(error)) {
        const retryAfter = error instanceof GoogleApiError ? error.retryAfterMs : undefined;
        blocked.set(row.account_email, now + (retryAfter ?? RATE_LIMIT_DELAY_MS));
        continue;
      }
      const attempts =
        error instanceof AttachmentUnavailableError
          ? MAX_ATTACHMENT_DOWNLOAD_ATTEMPTS
          : row.download_attempts + 1;
      database
        .prepare(
          `UPDATE email_attachments SET download_attempts = ?, download_error = ?, next_attempt_at = ?
           WHERE id = ?`
        )
        .run(
          attempts,
          error instanceof Error ? error.message : String(error),
          now + 2 ** attempts * 60_000,
          row.id
        );
      publishStateChange('attachments');
    }
  }
  return rows.length === BATCH_SIZE && attempted > 0;
}

export type AttachmentWorker = { wake(): void; close(): void };

export function startAttachmentWorker(
  database: DatabaseSync,
  dependencies: WorkerDependencies = {}
): AttachmentWorker {
  let timer: ReturnType<typeof setTimeout> | undefined;
  let running = false;
  let again = false;
  let closed = false;
  const blockedAccounts = new Map<string, number>();
  const now = () => dependencies.now?.() ?? Date.now();

  try {
    const removed = removeOrphanAttachmentFiles(database);
    if (removed > 0) console.info('Removed attachment files without a message.', { removed });
  } catch (error) {
    console.error('Could not check the attachment files.', error);
  }

  const scanAccounts = async () => {
    const due = database
      .prepare(
        `SELECT email FROM accounts WHERE google_refresh_token IS NOT NULL AND enabled = 1
         AND (attachments_scanned_at IS NULL OR attachments_scanned_at < ?)`
      )
      .all(new Date(now() - SCAN_INTERVAL_MS).toISOString()) as { email: string }[];
    for (const { email } of due) {
      if ((blockedAccounts.get(email) ?? 0) > now()) continue;
      const account = listAccounts(database).find((item) => item.email === email);
      if (!account) continue;
      try {
        const indexed = await scanAccountAttachments(database, account, {
          request: dependencies.request,
          listIds: dependencies.listIds,
          now: new Date(now()),
        });
        if (indexed > 0)
          console.info('Indexed attachments of stored messages.', { email, indexed });
      } catch (error) {
        // Try again later. A scan resumes with the messages that it did not index.
        blockedAccounts.set(
          email,
          now() + (isGoogleRateLimitError(error) ? RATE_LIMIT_DELAY_MS : 5 * RATE_LIMIT_DELAY_MS)
        );
        console.error('Attachment scan failed.', { email, error });
      }
    }
  };

  const schedule = (delay: number) => {
    if (closed) return;
    if (timer) clearTimeout(timer);
    timer = setTimeout(() => void run(), delay);
    timer.unref?.();
  };

  const run = async () => {
    if (closed) return;
    if (running) {
      again = true;
      return;
    }
    running = true;
    let more = false;
    try {
      more = await downloadPendingAttachments(database, { ...dependencies, blockedAccounts });
      if (!more) await scanAccounts();
    } catch (error) {
      console.error('Attachment download failed.', error);
    } finally {
      running = false;
      const rerun = again;
      again = false;
      if (more || rerun) schedule(250);
      else {
        const next = database
          .prepare(
            `SELECT min(next_attempt_at) AS next FROM email_attachments
             WHERE storage_path IS NULL AND removed_at IS NULL AND auto_download = 1
             AND download_attempts < ?`
          )
          .get(MAX_ATTACHMENT_DOWNLOAD_ATTEMPTS) as { next: number | null };
        const blockedUntil = Math.min(...blockedAccounts.values(), Infinity);
        const wakeAt = Math.min(next.next ?? Infinity, blockedUntil);
        schedule(Math.max(1000, Math.min(IDLE_DELAY_MS, wakeAt - now())));
      }
    }
  };

  // New messages can bring new attachments.
  const unsubscribe = subscribeStateChanges((scopes) => {
    if ([...scopes].some((scope) => scope === 'mail' || scope === 'all')) schedule(2000);
  });

  schedule(5000);
  return {
    wake() {
      schedule(0);
    },
    close() {
      closed = true;
      unsubscribe();
      if (timer) clearTimeout(timer);
    },
  };
}

const key = Symbol.for('email-check.attachments');
const shared = globalThis as typeof globalThis & { [key]?: AttachmentWorker };
export function attachmentWorker(): AttachmentWorker {
  return (shared[key] ??= startAttachmentWorker(getDatabase()));
}
