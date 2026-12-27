import type { DatabaseSync } from 'node:sqlite';
import { z } from 'zod';
import { UNDO_SEND_SECONDS, type Draft } from '$lib/composer';
import {
  checkUncertainDraft,
  createDraft,
  discardDraft,
  getDraft,
  queueDraft,
  returnUncertainToDraft,
  saveDraft,
  undoQueuedDraft,
} from '../composer';
import { getEmailRowId } from '../db';
import { queueGmailAccountWork } from '../gmail-account-queue';
import { googleApiRequest } from '../google-api';
import {
  ClientError,
  delivery,
  draftFields,
  fileBudget,
  mailInput,
  operationId,
  receipt,
  upload,
} from './actions';
import { snapshot } from './mail';

const version = z.number().int().nonnegative();
const target = z.object({ id: operationId, version });
const account = z.string().min(1).max(1024).optional();
const sharedMail = mailInput.extend({
  version: version.optional(),
  // Keep existing bytes on the server. A missing upload is never an empty file.
  files: z
    .array(
      z.union([
        z.object({ id: operationId, onServer: z.literal(true), data: z.never().optional() }),
        upload.extend({ id: operationId, onServer: z.literal(false).optional() }),
      ])
    )
    .max(100)
    .optional(),
});

export const draftsInput = z.discriminatedUnion('action', [
  z.object({ action: z.literal('list'), account }),
  z.object({ action: z.literal('open'), id: operationId, account }),
  target.extend({ action: z.literal('file'), file: operationId }),
  z.object({ action: z.literal('save'), requestId: operationId, mail: sharedMail }),
  target.extend({ action: z.literal('discard') }),
  target.extend({ action: z.literal('queue'), requestId: operationId, confirmed: z.literal(true) }),
  target.extend({ action: z.literal('undo') }),
  target.extend({ action: z.literal('check') }),
  target.extend({ action: z.literal('recover'), checkedSent: z.literal(true) }),
]);
type Command = z.infer<typeof draftsInput>;

function conflict(): never {
  throw new ClientError(
    409,
    'This draft changed on the server. Review the latest version in Drafts.'
  );
}

function current(db: DatabaseSync, command: z.infer<typeof target>) {
  const draft = getDraft(db, command.id);
  if (draft.version !== command.version) conflict();
  return draft;
}

function sourceMessage(db: DatabaseSync, draft: Draft) {
  if (draft.sourceEmailId == null) return null;
  const row = db.prepare('SELECT gmail_id FROM emails WHERE id = ?').get(draft.sourceEmailId);
  return row ? String(row.gmail_id) : null;
}

function opened(db: DatabaseSync, draft: Draft) {
  return {
    status: draft.status,
    sendAt: draft.sendAt,
    mail: {
      id: draft.id,
      version: draft.version,
      account: draft.accountEmail,
      mode: draft.mode,
      source: sourceMessage(db, draft) ?? undefined,
      to: draft.to,
      cc: draft.cc,
      bcc: draft.bcc,
      subject: draft.subject,
      text: draft.text,
      html: draft.html,
      files: draft.attachments.map(({ id, filename, contentType, size }) => ({
        id,
        filename,
        mimeType: contentType,
        size,
        onServer: true,
      })),
    },
  };
}

async function save(
  db: DatabaseSync,
  command: Extract<Command, { action: 'save' }>,
  google: typeof googleApiRequest
) {
  const { mail, requestId } = command;
  const record = receipt(db, { id: requestId, ...command });
  if (record.complete) {
    // Never adopt a later web edit as the result of a lost save response.
    const draft = getDraft(db, mail.id);
    if (draft.version !== record.resultId || draft.status !== 'draft') conflict();
    return opened(db, draft);
  }
  const files = mail.files ?? [];
  const keep = new Set(files.map((file) => file.id));
  if (keep.size !== files.length) throw new ClientError(400, 'Duplicate attachment.');
  const total = files.reduce(
    (n, file) => n + (file.onServer ? 0 : Buffer.byteLength(file.data, 'base64')),
    0
  );
  if (total > fileBudget)
    throw new ClientError(413, 'Choose attachments that total 25 MiB or less.');

  function write(draft: Draft) {
    if (draft.mode !== mail.mode || sourceMessage(db, draft) !== (mail.source ?? null)) conflict();
    if (draft.mode !== 'new' && draft.accountEmail !== mail.account) conflict();
    const existing = new Set(draft.attachments.map((file) => file.id));
    for (const file of files) {
      if (file.onServer) {
        if (mail.version == null || !existing.has(file.id)) conflict();
      } else {
        if (db.prepare('SELECT 1 FROM draft_attachments WHERE id = ?').get(file.id)) conflict();
        db.prepare('INSERT INTO draft_attachments VALUES (?, ?, ?, ?, ?)').run(
          file.id,
          draft.id,
          file.filename,
          file.mimeType,
          Buffer.from(file.data, 'base64')
        );
      }
    }
    // Forward attachments fetched during creation were never in the device's list.
    // Omission preserves all existing files. Only an explicit list removes files.
    if (mail.version != null && mail.files != null) {
      for (const id of existing) {
        if (!keep.has(id))
          db.prepare('DELETE FROM draft_attachments WHERE draft_id = ? AND id = ?').run(
            draft.id,
            id
          );
      }
    }
    const saved = saveDraft(db, draft.id, draft.version, draftFields(mail));
    record.save(saved.version);
    return saved;
  }

  if (mail.version != null) {
    db.exec('BEGIN IMMEDIATE');
    try {
      const result = opened(db, write(current(db, { id: mail.id, version: mail.version })));
      db.exec('COMMIT');
      return result;
    } catch (error) {
      db.exec('ROLLBACK');
      throw error;
    }
  }

  if (db.prepare('SELECT 1 FROM email_drafts WHERE id = ?').get(mail.id)) conflict();
  const sourceEmailId = mail.source ? getEmailRowId(db, mail.account, mail.source) : null;
  if (mail.mode === 'new' ? mail.source != null : !sourceEmailId) conflict();
  const draft = await createDraft(
    db,
    {
      id: mail.id,
      mode: mail.mode,
      account: mail.account,
      sourceEmailId: sourceEmailId ?? undefined,
    },
    google,
    true,
    write
  );
  return opened(db, draft);
}

export async function nativeDrafts(db: DatabaseSync, command: Command, google = googleApiRequest) {
  switch (command.action) {
    case 'list': {
      // Do not read the HTML, raw MIME or attachment bytes for the draft browser.
      const drafts = db
        .prepare(`SELECT id, account_email AS account, subject, to_addresses AS "to",
        status, version, updated_at AS updatedAt, send_at AS sendAt,
        (SELECT count(*) FROM draft_attachments WHERE draft_id = d.id) AS fileCount
        FROM email_drafts d WHERE status != 'sent' AND (? IS NULL OR account_email = ?)
        ORDER BY updated_at DESC, id`)
        .all(command.account ?? null, command.account ?? null);
      return { drafts };
    }
    case 'open':
      return snapshot(db, () => {
        const draft = getDraft(db, command.id);
        if (command.account && draft.accountEmail !== command.account)
          throw new ClientError(404, 'The draft is not available in this account.');
        return opened(db, draft);
      });
    case 'file':
      return snapshot(db, () => {
        current(db, command);
        const row = db
          .prepare('SELECT content FROM draft_attachments WHERE draft_id = ? AND id = ?')
          .get(command.id, command.file);
        if (!row) throw new ClientError(404, 'The file is no longer available.');
        return { data: Buffer.from(row.content as Uint8Array).toString('base64') };
      });
    case 'save':
      return queueGmailAccountWork(command.mail.account, () => save(db, command, google));
    case 'discard':
      discardDraft(db, command.id, command.version);
      return { discarded: true };
    case 'queue':
      return queueGmailAccountWork(getDraft(db, command.id).accountEmail, async () => {
        const record = receipt(db, { id: command.requestId, command });
        if (record.complete) {
          const draft = getDraft(db, command.id);
          return { ...delivery(draft), version: record.resultId };
        }
        const draft = await queueDraft(db, command.id, command.version, UNDO_SEND_SECONDS);
        record.save(draft.version);
        return { ...delivery(draft), version: draft.version };
      });
    case 'undo':
      current(db, command);
      return delivery(undoQueuedDraft(db, command.id));
    case 'check':
      current(db, command);
      return delivery(await checkUncertainDraft(db, command.id, google));
    case 'recover':
      if (current(db, command).status !== 'uncertain') conflict();
      return delivery(returnUncertainToDraft(db, command.id));
  }
}
