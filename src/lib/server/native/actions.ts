import { createHash } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';
import { z } from 'zod';
import { UNDO_SEND_SECONDS, type Draft } from '$lib/composer';
import {
  addDraftAttachment,
  createDraft,
  discardDraft,
  DraftError,
  escapeHtml,
  getDraft,
  queueDraft,
  saveDraft,
  undoQueuedDraft,
} from '../composer';
import { getEmailRowId, listAccounts, setThreadSnooze } from '../db';
import { queueGmailAccountWork } from '../gmail-account-queue';
import { applyGmailMessageAction, labelChanges } from '../gmail-actions';
import { GoogleApiError, googleApiRequest, isGoogleRateLimitError } from '../google-api';
import { readThreads, snapshot } from './mail';

export class ClientError extends Error {
  constructor(
    readonly status: number,
    message: string,
    readonly retryAfterSeconds?: number
  ) {
    super(message);
  }
}

const gmailRetryTimes = new WeakMap<DatabaseSync, Map<string, number>>();

function gmailRateLimit(retryAfterMs: number) {
  return new ClientError(
    429,
    'Gmail is limiting requests. Email Check will try again during sync.',
    Math.ceil(retryAfterMs / 1000)
  );
}

const identifier = z.string().min(1).max(1024);
export const threadId = z.object({ account: identifier, key: identifier });
export const operationId = z.string().uuid().toLowerCase();
export const changeInput = z
  .object({
    id: operationId,
    thread: threadId,
    messages: z.array(identifier).min(1).max(1000),
    action: z.enum([
      'markRead',
      'markUnread',
      'star',
      'unstar',
      'archive',
      'unarchive',
      'delete',
      'snooze',
      'unsnooze',
    ]),
    wakeAt: z.number().int().positive().max(8640000000000000).optional(),
  })
  .refine(
    (input) =>
      (input.action === 'snooze' || input.action === 'unsnooze') === (input.wakeAt !== undefined)
  );

export function connectedAccount(db: DatabaseSync, email: string) {
  const account = listAccounts(db).find((item) => item.email === email);
  if (!account?.enabled || !account.refreshToken)
    throw new ClientError(409, 'Reconnect and enable this account in Email Check on the web.');
  return account;
}

// A request may have completed even when the device lost the response.
// Remember its ID so a retry does not reverse a later change on another device.
export function receipt<T extends { id: string }>(db: DatabaseSync, command: T) {
  const digest = createHash('sha256').update(JSON.stringify(command)).digest('hex');
  const previous = db
    .prepare('SELECT digest, result_id FROM native_receipts WHERE id = ?')
    .get(command.id);
  if (previous && previous.digest !== digest)
    throw new ClientError(409, 'This request ID is already in use.');
  return {
    complete: Boolean(previous),
    resultId: previous?.result_id == null ? null : Number(previous.result_id),
    save: (resultId: number | null = null) =>
      db
        .prepare(
          'INSERT INTO native_receipts (id, digest, result_id, completed_at) VALUES (?, ?, ?, ?)'
        )
        .run(command.id, digest, resultId, Date.now()),
  };
}

// A late request must not change a newer snooze set on another device. Store
// each success so a partial failure still has a wake time and can be retried.
async function changeSnooze(
  db: DatabaseSync,
  command: z.infer<typeof changeInput>,
  account: ReturnType<typeof connectedAccount>,
  targets: { id: number; gmailId: string; labels: string[] }[],
  request: typeof googleApiRequest
) {
  const { thread, action, wakeAt } = command;
  if (!wakeAt || (action === 'snooze' && wakeAt <= Date.now())) return;
  const existing = db
    .prepare(
      'SELECT wake_at, email_ids_json FROM snoozes WHERE account_email = ? AND thread_key = ?'
    )
    .get(thread.account, thread.key);
  if (existing && existing.wake_at !== wakeAt)
    throw new ClientError(
      409,
      'The snooze time changed on another device. Review this conversation.'
    );
  const saved = new Set<number>(existing ? JSON.parse(String(existing.email_ids_json)) : []);
  for (const target of targets) {
    if (action === 'snooze') {
      if (!target.labels.includes('INBOX')) continue;
      await applyGmailMessageAction(db, account, target.gmailId, 'archive', request);
      saved.add(target.id);
    } else {
      if (!saved.has(target.id)) continue;
      if (!target.labels.includes('INBOX'))
        await applyGmailMessageAction(db, account, target.gmailId, 'unarchive', request);
      saved.delete(target.id);
    }
    setThreadSnooze(db, thread.account, thread.key, [...saved], wakeAt);
  }
}

export function changeMail(
  db: DatabaseSync,
  command: z.infer<typeof changeInput>,
  request = googleApiRequest
) {
  const { thread, action, messages } = command;
  return queueGmailAccountWork(thread.account, async () => {
    const record = receipt(db, command);
    if (!record.complete) {
      const account = connectedAccount(db, thread.account);
      let retryTimes = gmailRetryTimes.get(db);
      if (!retryTimes) gmailRetryTimes.set(db, (retryTimes = new Map()));
      const retryTime = retryTimes.get(account.email);
      if (retryTime !== undefined) {
        const remaining = retryTime - Date.now();
        if (remaining > 0) throw gmailRateLimit(remaining);
        retryTimes.delete(account.email);
      }
      const lookup = db.prepare(`SELECT id, deleted_at, labels_json FROM emails
        WHERE account_email = ? AND thread_key = ? AND gmail_id = ?`);
      // Resolve *all* targets before the first write. Never apply an old action
      // to a new arrival, a reused row ID, or the same Gmail ID in another account.
      const targets = [...new Set(messages)].flatMap((id) => {
        const row = lookup.get(thread.account, thread.key, id);
        if (!row) throw new ClientError(409, 'This thread changed. Review the pending action.');
        return row.deleted_at != null
          ? []
          : [
              {
                id: Number(row.id),
                gmailId: id,
                labels: JSON.parse(String(row.labels_json)) as string[],
              },
            ];
      });
      try {
        if (action === 'snooze' || action === 'unsnooze') {
          await changeSnooze(db, command, account, targets, request);
        } else {
          for (const { labels, gmailId } of targets) {
            if (action !== 'delete') {
              const change = labelChanges[action];
              // On partial failure the server has already saved each successful change.
              if (
                'addLabelIds' in change
                  ? labels.includes(change.addLabelIds[0])
                  : !labels.includes(change.removeLabelIds[0])
              )
                continue;
            }
            await applyGmailMessageAction(db, account, gmailId, action, request);
          }
        }
      } catch (error) {
        if (!(error instanceof GoogleApiError) || !isGoogleRateLimitError(error)) throw error;
        // Keep the wait outside the queue so Gmail history work can still run.
        const retryAfterMs = Math.max(1000, error.retryAfterMs ?? 15_000);
        retryTimes.set(account.email, Date.now() + retryAfterMs);
        throw gmailRateLimit(retryAfterMs);
      }
      record.save();
    }
    return snapshot(db, () => ({ thread: readThreads(db, [thread])[0] ?? null }));
  });
}

// The MIME builder also checks the final encoded message against the Gmail limit.
export const fileBudget = 25 * 1024 * 1024;
export const upload = z.object({
  filename: z
    .string()
    .min(1)
    .max(255)
    .regex(/^[^/\\\r\n]+$/),
  mimeType: z
    .string()
    .max(255)
    .regex(/^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/i),
  data: z
    .string()
    .max(4 * Math.ceil(fileBudget / 3))
    .base64(),
});

export const mailInput = z.object({
  id: operationId,
  account: identifier,
  mode: z.enum(['new', 'reply', 'replyAll', 'forward']),
  source: identifier.optional(),
  to: z.string().max(8192),
  cc: z.string().max(8192),
  bcc: z.string().max(8192),
  subject: z.string().max(4096),
  text: z.string().max(4_000_000),
  html: z.string().max(36_700_160).optional(),
});

export const submitInput = mailInput.extend({
  files: z.array(upload).max(100).optional(),
});

export function draftFields(command: z.infer<typeof mailInput>) {
  return {
    accountEmail: command.account,
    to: command.to,
    cc: command.cc,
    bcc: command.bcc,
    subject: command.subject,
    text: command.text,
    html: command.html ?? escapeHtml(command.text).replace(/\r?\n/g, '<br>'),
  };
}

export function delivery(draft: Draft) {
  return { id: draft.id, status: draft.status, sendAt: draft.sendAt };
}

export function submitMail(
  db: DatabaseSync,
  command: z.infer<typeof submitInput>,
  request = googleApiRequest
) {
  return queueGmailAccountWork(command.account, async () => {
    const record = receipt(db, command);
    if (record.complete) return delivery(getDraft(db, command.id));
    connectedAccount(db, command.account);
    const sourceEmailId = command.source
      ? (getEmailRowId(db, command.account, command.source) ?? undefined)
      : undefined;
    if (command.mode !== 'new' && !sourceEmailId)
      throw new ClientError(409, 'The original email is no longer available.');
    if (command.mode === 'new' && command.source)
      throw new ClientError(400, 'A new message cannot have a reply source.');

    // A crash between draft creation and the receipt must never queue a second copy.
    if (db.prepare('SELECT 1 FROM email_drafts WHERE id = ?').get(command.id))
      throw new ClientError(
        409,
        'Check Drafts and Sent in Email Check on the web before you send again.'
      );
    const files = command.files ?? [];
    if (files.reduce((sum, file) => sum + Buffer.byteLength(file.data, 'base64'), 0) > fileBudget)
      throw new ClientError(413, 'Choose attachments that total 25 MiB or less.');
    let draft = await createDraft(
      db,
      {
        id: command.id,
        mode: command.mode,
        account: command.account,
        sourceEmailId,
      },
      request
    );
    try {
      draft = saveDraft(db, draft.id, draft.version, draftFields(command));
      for (const file of files) {
        draft = addDraftAttachment(
          db,
          draft.id,
          draft.version,
          file.filename,
          file.mimeType,
          Buffer.from(file.data, 'base64')
        );
      }
      const queued = await queueDraft(db, draft.id, draft.version, UNDO_SEND_SECONDS);
      record.save(queued.version);
      return delivery(queued);
    } catch (error) {
      const current = getDraft(db, draft.id);
      if (current.status === 'draft' && current.version === draft.version)
        discardDraft(db, draft.id, draft.version);
      throw error;
    }
  });
}

export function deliveryStatus(db: DatabaseSync, ids: string[]) {
  const query = db.prepare(`SELECT d.id, d.status, d.send_at AS sendAt
      FROM email_drafts d WHERE d.id = ?`);
  return { deliveries: ids.flatMap((id) => query.all(id)) };
}

export function undoSubmission(db: DatabaseSync, id: string) {
  const record = db.prepare('SELECT result_id FROM native_receipts WHERE id = ?').get(id);
  if (!record) throw new DraftError('The server has no record of this send.', 404);
  // Older receipts have no version. The same draft may have been queued again.
  if (record.result_id == null)
    throw new DraftError('Review this message in Drafts before you undo the send.', 409);
  return delivery(undoQueuedDraft(db, id, Number(record.result_id)));
}
