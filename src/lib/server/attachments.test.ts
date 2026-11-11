import { afterEach, beforeEach, describe, expect, it } from 'bun:test';
import type { DatabaseSync } from 'node:sqlite';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import {
  attachmentFilePath,
  getAttachmentRecord,
  getAttachmentStorageStats,
  largestAttachmentIdsOver,
  listManagedAttachments,
  removeStoredAttachments,
  restoreAttachments,
  storedAttachmentIdsBefore,
} from './attachment-store';
import {
  downloadPendingAttachments,
  readAttachmentContent,
  removeOrphanAttachmentFiles,
  scanAccountAttachments,
} from './attachments';
import { createDatabase, getThreadEmails, upsertAccount, upsertEmails } from './db';
import { GoogleApiError, gmailAttachmentParts, normalizeGmailMessage } from './google-api';
import type { IncomingEmail } from './types';

let database: DatabaseSync;
let directory: string;
const account = 'owner@example.com';

beforeEach(() => {
  directory = mkdtempSync(join(tmpdir(), 'attachments-test-'));
  process.env.ATTACHMENTS_PATH = directory;
  database = createDatabase(':memory:');
  upsertAccount(database, { email: account, refreshToken: 'token' });
});

afterEach(() => {
  database.close();
  delete process.env.ATTACHMENTS_PATH;
  rmSync(directory, { recursive: true, force: true });
});

const encode = (text: string) => Buffer.from(text).toString('base64url');

function email(
  id: string,
  attachments: IncomingEmail['attachments'],
  date = '2026-01-02'
): IncomingEmail {
  return {
    id,
    threadId: `thread-${id}`,
    from: 'Sender <sender@example.com>',
    subject: `Message ${id}`,
    date,
    labels: ['INBOX'],
    attachments,
  };
}

function emailId(gmailId: string): number {
  return (
    database.prepare('SELECT id FROM emails WHERE gmail_id = ?').get(gmailId) as { id: number }
  ).id;
}

function attachmentId(gmailId: string, partId = '1'): number {
  return (
    database
      .prepare(
        'SELECT a.id FROM email_attachments a JOIN emails e ON e.id = a.email_id WHERE e.gmail_id = ? AND a.part_id = ?'
      )
      .get(gmailId, partId) as { id: number }
  ).id;
}

describe('Gmail attachment parts', () => {
  it('finds named files and inline images, and skips body parts', () => {
    const message = normalizeGmailMessage({
      id: 'm1',
      payload: {
        partId: '',
        mimeType: 'multipart/mixed',
        parts: [
          {
            partId: '0',
            mimeType: 'multipart/related',
            parts: [
              {
                partId: '0.0',
                mimeType: 'text/html',
                body: { data: encode('<img src="cid:logo">') },
              },
              {
                partId: '0.1',
                mimeType: 'image/png',
                filename: '',
                headers: [{ name: 'Content-ID', value: '<logo>' }],
                body: { attachmentId: 'gmail-logo', size: 40 },
              },
            ],
          },
          {
            partId: '1',
            mimeType: 'application/pdf',
            filename: 'report.pdf',
            headers: [{ name: 'Content-Disposition', value: 'attachment; filename="report.pdf"' }],
            body: { attachmentId: 'gmail-report', size: 1200 },
          },
          {
            partId: '2',
            mimeType: 'text/plain',
            filename: 'notes.txt',
            headers: [{ name: 'Content-Disposition', value: 'attachment' }],
            body: { data: encode('hello'), size: 5 },
          },
        ],
      },
    });
    expect(message.bodyHtml).toBe('<img src="cid:logo">');
    expect(message.attachments).toEqual([
      {
        partId: '0.1',
        filename: 'attachment-0.1.png',
        mimeType: 'image/png',
        size: 40,
        gmailAttachmentId: 'gmail-logo',
        data: undefined,
        contentId: 'logo',
        inline: true,
      },
      {
        partId: '1',
        filename: 'report.pdf',
        mimeType: 'application/pdf',
        size: 1200,
        gmailAttachmentId: 'gmail-report',
        data: undefined,
        contentId: undefined,
        inline: false,
      },
      {
        partId: '2',
        filename: 'notes.txt',
        mimeType: 'text/plain',
        size: 5,
        gmailAttachmentId: undefined,
        data: encode('hello'),
        contentId: undefined,
        inline: false,
      },
    ]);
  });

  it('returns no parts for a plain message', () => {
    expect(
      gmailAttachmentParts({ partId: '', mimeType: 'text/plain', body: { data: encode('x') } })
    ).toEqual([]);
  });
});

describe('attachment storage', () => {
  it('stores metadata with the message and writes small parts at once', () => {
    upsertEmails(database, account, [
      email('m1', [
        {
          partId: '1',
          filename: 'a.pdf',
          mimeType: 'application/pdf',
          size: 10,
          gmailAttachmentId: 'x',
          inline: false,
        },
        {
          partId: '2',
          filename: 'b.txt',
          mimeType: 'text/plain',
          size: 5,
          data: encode('hello'),
          inline: false,
        },
      ]),
    ]);
    const [stored] = getThreadEmails(database, emailId('m1'));
    expect(stored.attachments?.map((item) => [item.filename, item.status])).toEqual([
      ['a.pdf', 'pending'],
      ['b.txt', 'stored'],
    ]);
    const record = getAttachmentRecord(database, attachmentId('m1', '2'))!;
    expect(readFileSync(attachmentFilePath(record.storagePath!), 'utf8')).toBe('hello');
  });

  it('keeps the attachments when a later upsert has no MIME parts', () => {
    upsertEmails(database, account, [
      email('m1', [
        {
          partId: '1',
          filename: 'a.pdf',
          mimeType: 'application/pdf',
          size: 10,
          gmailAttachmentId: 'x',
          inline: false,
        },
      ]),
    ]);
    upsertEmails(database, account, [{ ...email('m1', undefined), labels: ['INBOX', 'STARRED'] }]);
    expect(getThreadEmails(database, emailId('m1'))[0].attachments).toHaveLength(1);
  });

  it('downloads pending attachments, and gets a new Gmail ID when the stored one fails', async () => {
    upsertEmails(database, account, [
      email('m1', [
        {
          partId: '1',
          filename: 'a.pdf',
          mimeType: 'application/pdf',
          size: 3,
          gmailAttachmentId: 'old',
          inline: false,
        },
      ]),
    ]);
    const urls: string[] = [];
    const request = (async (_account: unknown, url: string) => {
      urls.push(url);
      if (url.endsWith('/attachments/old')) throw new GoogleApiError('Invalid', 400);
      if (url.endsWith('/attachments/new')) return { data: encode('pdf') };
      return {
        payload: {
          parts: [
            {
              partId: '1',
              filename: 'a.pdf',
              mimeType: 'application/pdf',
              body: { attachmentId: 'new', size: 3 },
            },
          ],
        },
      };
    }) as never;
    await downloadPendingAttachments(database, { request });
    const record = getAttachmentRecord(database, attachmentId('m1'))!;
    expect(record.status).toBe('stored');
    expect(record.gmailAttachmentId).toBe('new');
    expect(readFileSync(attachmentFilePath(record.storagePath!), 'utf8')).toBe('pdf');
    expect(urls.map((url) => url.split('/messages/')[1])).toEqual([
      'm1/attachments/old',
      'm1',
      'm1/attachments/new',
    ]);
  });

  it('records failures and stops after Gmail says the attachment is gone', async () => {
    upsertEmails(database, account, [
      email('m1', [
        {
          partId: '1',
          filename: 'a.pdf',
          mimeType: 'application/pdf',
          size: 3,
          gmailAttachmentId: 'old',
          inline: false,
        },
      ]),
    ]);
    const request = (async () => {
      throw new GoogleApiError('Not found', 404);
    }) as never;
    await downloadPendingAttachments(database, { request });
    const record = getAttachmentRecord(database, attachmentId('m1'))!;
    expect(record.status).toBe('failed');
    expect(record.error).toBe('Gmail no longer has this message.');
  });

  it('removes local files but keeps the attachment in the thread', async () => {
    upsertEmails(database, account, [
      email('m1', [
        {
          partId: '1',
          filename: 'a.txt',
          mimeType: 'text/plain',
          size: 5,
          data: encode('hello'),
          inline: false,
        },
      ]),
    ]);
    const id = attachmentId('m1');
    const path = attachmentFilePath(getAttachmentRecord(database, id)!.storagePath!);
    expect(removeStoredAttachments(database, [id])).toEqual({ count: 1, bytes: 5 });
    expect(existsSync(path)).toBe(false);
    expect(getThreadEmails(database, emailId('m1'))[0].attachments?.[0].status).toBe('removed');

    // The worker does not download it again, and opening it reads from Gmail without a new copy.
    let calls = 0;
    const request = (async () => {
      calls += 1;
      return {
        payload: { parts: [{ partId: '1', filename: 'a.txt', body: { data: encode('hello') } }] },
      };
    }) as never;
    await downloadPendingAttachments(database, { request });
    expect(calls).toBe(0);
    const content = await readAttachmentContent(
      database,
      getAttachmentRecord(database, id)!,
      request
    );
    expect(content.toString()).toBe('hello');
    expect(getAttachmentRecord(database, id)!.status).toBe('removed');

    expect(restoreAttachments(database, [id])).toBe(1);
    await downloadPendingAttachments(database, { request });
    expect(getAttachmentRecord(database, id)!.status).toBe('stored');
  });

  it('selects the oldest and the largest stored attachments', () => {
    const file = (partId: string, size: number) => ({
      partId,
      filename: `${partId}.bin`,
      mimeType: 'application/octet-stream',
      size,
      data: encode('x'.repeat(size)),
      inline: false,
    });
    upsertEmails(database, account, [
      email('old', [file('1', 100)], '2020-01-01T00:00:00Z'),
      email('new', [file('1', 300), file('2', 50)], '2026-01-01T00:00:00Z'),
    ]);
    expect(getAttachmentStorageStats(database).stored).toEqual({ count: 3, bytes: 450 });
    expect(storedAttachmentIdsBefore(database, Date.parse('2021-01-01'))).toEqual({
      ids: [attachmentId('old')],
      bytes: 100,
    });
    expect(largestAttachmentIdsOver(database, 200)).toEqual({
      ids: [attachmentId('new', '1')],
      bytes: 300,
    });
    expect(largestAttachmentIdsOver(database, 500).ids).toEqual([]);
    expect(
      listManagedAttachments(database, { sort: 'date', direction: 'asc' }).attachments.map(
        (item) => item.filename
      )[0]
    ).toBe('1.bin');
    expect(listManagedAttachments(database).attachments.map((item) => item.size)).toEqual([
      300, 100, 50,
    ]);
  });

  it('indexes attachments of messages that were stored before attachment support', async () => {
    upsertEmails(database, account, [{ ...email('m1', undefined) }, { ...email('m2', undefined) }]);
    const listIds = (async (_account: unknown, query: string) => {
      expect(query).toBe('has:attachment');
      return ['m1', 'missing'];
    }) as never;
    const request = (async (_account: unknown, url: string) => {
      expect(url.endsWith('/messages/m1')).toBe(true);
      return {
        payload: {
          parts: [
            {
              partId: '1',
              filename: 'a.pdf',
              mimeType: 'application/pdf',
              body: { attachmentId: 'x', size: 9 },
            },
          ],
        },
      };
    }) as never;
    const indexed = await scanAccountAttachments(
      database,
      { email: account, refreshToken: 'token' },
      { request, listIds }
    );
    expect(indexed).toBe(1);
    expect(getThreadEmails(database, emailId('m1'))[0].attachments?.[0].filename).toBe('a.pdf');
    const scanned = database
      .prepare('SELECT attachments_scanned_at FROM accounts WHERE email = ?')
      .get(account) as { attachments_scanned_at: string | null };
    expect(scanned.attachments_scanned_at).not.toBeNull();
  });

  it('does not download historical import attachments until a person opens one', async () => {
    upsertEmails(
      database,
      account,
      [
        email('m1', [
          {
            partId: '1',
            filename: 'a.pdf',
            mimeType: 'application/pdf',
            size: 3,
            gmailAttachmentId: 'x',
            inline: false,
          },
          {
            partId: '2',
            filename: 'b.txt',
            mimeType: 'text/plain',
            size: 5,
            data: encode('hello'),
            inline: false,
          },
        ]),
      ],
      { downloadAttachments: false }
    );
    expect(
      getThreadEmails(database, emailId('m1'))[0].attachments?.map((item) => item.status)
      // A small part comes with the message, so saving it needs no download.
    ).toEqual(['remote', 'stored']);
    expect(getAttachmentStorageStats(database).remote).toEqual({ count: 1, bytes: 3 });

    let calls = 0;
    const request = (async () => {
      calls += 1;
      return { data: encode('pdf') };
    }) as never;
    await downloadPendingAttachments(database, { request });
    expect(calls).toBe(0);

    // Opening it from the thread downloads and keeps it.
    const id = attachmentId('m1');
    const content = await readAttachmentContent(
      database,
      getAttachmentRecord(database, id)!,
      request
    );
    expect(content.toString()).toBe('pdf');
    expect(getAttachmentRecord(database, id)!.status).toBe('stored');

    // Download in settings lets the worker get it.
    upsertEmails(
      database,
      account,
      [
        email('m3', [
          {
            partId: '1',
            filename: 'd.bin',
            mimeType: 'application/octet-stream',
            size: 1,
            gmailAttachmentId: 'z',
            inline: false,
          },
        ]),
      ],
      { downloadAttachments: false }
    );
    expect(restoreAttachments(database, [attachmentId('m3')])).toBe(1);
    expect(getAttachmentRecord(database, attachmentId('m3'))!.status).toBe('pending');

    // A normal sync of the same message turns automatic download on again.
    upsertEmails(
      database,
      account,
      [
        email('m2', [
          {
            partId: '1',
            filename: 'c.bin',
            mimeType: 'application/octet-stream',
            size: 1,
            gmailAttachmentId: 'y',
            inline: false,
          },
        ]),
      ],
      { downloadAttachments: false }
    );
    upsertEmails(database, account, [
      email('m2', [
        {
          partId: '1',
          filename: 'c.bin',
          mimeType: 'application/octet-stream',
          size: 1,
          gmailAttachmentId: 'y',
          inline: false,
        },
      ]),
    ]);
    expect(getAttachmentRecord(database, attachmentId('m2'))!.status).toBe('pending');
  });

  it('does not download the attachments of imported messages that it indexes later', async () => {
    upsertEmails(database, account, [email('m1', undefined), email('m2', undefined)]);
    database.exec(`INSERT INTO historical_backfills (id, account_email, query, status, delay_ms, next_run_at, created_at, updated_at)
      VALUES ('job', '${account}', '', 'complete', 0, 0, '', '')`);
    database.exec(`INSERT INTO historical_backfill_messages VALUES ('job', 'm1')`);
    const listIds = (async () => ['m1', 'm2']) as never;
    const request = (async () => ({
      payload: {
        parts: [
          {
            partId: '1',
            filename: 'a.pdf',
            mimeType: 'application/pdf',
            body: { attachmentId: 'x', size: 9 },
          },
        ],
      },
    })) as never;
    await scanAccountAttachments(
      database,
      { email: account, refreshToken: 'token' },
      { request, listIds }
    );
    expect(getAttachmentRecord(database, attachmentId('m1'))!.status).toBe('remote');
    expect(getAttachmentRecord(database, attachmentId('m2'))!.status).toBe('pending');
  });

  it('deletes files that no attachment refers to', () => {
    mkdirSync(join(directory, '0a'), { recursive: true });
    writeFileSync(join(directory, '0a', '10'), 'orphan');
    upsertEmails(database, account, [
      email('m1', [
        {
          partId: '1',
          filename: 'a.txt',
          mimeType: 'text/plain',
          size: 1,
          data: encode('a'),
          inline: false,
        },
      ]),
    ]);
    expect(removeOrphanAttachmentFiles(database)).toBe(1);
    const record = getAttachmentRecord(database, attachmentId('m1'))!;
    expect(existsSync(attachmentFilePath(record.storagePath!))).toBe(true);
  });
});
