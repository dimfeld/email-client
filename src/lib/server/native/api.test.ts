import { afterEach, beforeEach, expect, it, spyOn } from 'bun:test';
import { randomUUID } from 'node:crypto';
import { simpleParser } from 'mailparser';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { DatabaseSync } from 'node:sqlite';
import {
  changeEmailLabels,
  createDatabase,
  getEmailRowId,
  markDeleted,
  replaceCalendars,
  replaceContacts,
  saveClassification,
  upsertAccount,
  upsertEmails,
} from '../db';
import {
  addDraftAttachment,
  createDraft,
  getDraft,
  queueDraft,
  saveDraft,
  sendNextDraft,
  undoQueuedDraft,
} from '../composer';
import { GoogleApiError, type googleApiRequest } from '../google-api';
import { createNote } from '../notes';
import { createTodo } from '../todos';
import { handleNativeRequest } from './api';
import { mailManifest, readThreads } from './mail';
import { installNativeSync } from './schema';

let db: DatabaseSync;
const account = 'one@example.com',
  second = 'two@example.com';
const id = { account, key: 't:thread' };
const original = {
  id: 'original',
  threadId: 'thread',
  labels: ['INBOX', 'UNREAD'],
  date: '2026-12-01T04:00:00Z',
  subject: 'Owner approval',
  from: 'Sender <a@example.com>',
  to: account,
  headers: {
    'message-id': '<message@example.com>',
    'reply-to': 'r@example.com',
    cc: second + ', b@example.com',
    private: 'hidden',
  },
  bodyHtml:
    '<style>p{color:red}</style><p>Review <a href="https://example.com">it</a></p><img src="https://tracking.invalid/pixel">',
};
let serverId: string;
let calls: string[];
let google: typeof googleApiRequest;
const token = 'unit-test-only';

function api(
  operation: string,
  body: unknown = {},
  options: { authorization?: string; server?: string; token?: string } = {}
) {
  return handleNativeRequest(
    new Request('http://localhost/api/v1/' + operation, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        authorization: options.authorization ?? 'Bearer ' + token,
        'x-email-check-server': options.server ?? serverId,
      },
      body: JSON.stringify(body),
    }),
    operation,
    { database: db, token: options.token ?? token, google, wakeOutbox: () => {} }
  );
}

beforeEach(() => {
  db = createDatabase(':memory:');
  upsertAccount(db, {
    email: account,
    refreshToken: 'private-refresh',
    subscription: 'private-subscription',
  });
  upsertEmails(db, account, [original]);
  upsertEmails(db, second, [{ ...original, subject: 'Private to account two' }]);
  installNativeSync(db);
  serverId = mailManifest(db, 1, []).serverId;
  calls = [];
  google = (async (_account, url) => {
    calls.push(url);
    return {};
  }) as typeof googleApiRequest;
});
afterEach(() => db.close());

it('disables the API by default, authenticates before reading mail and binds operations to one database', async () => {
  expect((await api('manifest', {}, { token: '' })).status).toBe(404);
  for (const operation of [
    'manifest',
    'changes',
    'chat',
    'threads',
    'library',
    'organizer',
    'events',
    'invitation',
    'attachment',
    'avatar',
    'list',
    'domains',
    'importance',
    'change',
    'submit',
    'drafts',
    'delivery',
    'undo',
  ]) {
    const denied = await api(operation, {}, { authorization: 'Bearer wrong' });
    expect(denied.status).toBe(401);
    expect(denied.headers.get('cache-control')).toContain('no-store');
    expect(await denied.text()).not.toContain(account);
    expect((await api(operation, {}, { server: 'different' })).status).toBe(412);
  }
  expect((await api('threads', { ids: [id] }, { server: '' })).status).toBe(412);
  expect((await api('manifest', { limit: 1001 })).status).toBe(400);
  expect((await api('threads', { ids: Array(26).fill(id) })).status).toBe(400);
  expect((await api('unknown')).status).toBe(404);
  expect(calls).toHaveLength(0);
});

it('serves cached sender avatars through the native API', async () => {
  db.prepare('INSERT INTO avatar_images VALUES (?, ?, ?, ?)').run(
    'https://example.com/apple-touch-icon.png',
    'image/png',
    new Uint8Array([1, 2, 3]),
    Date.now() + 5000
  );
  const image = await api('avatar', { account, address: 'Sender@Example.COM' });
  expect(image.status).toBe(200);
  expect(image.headers.get('content-type')).toBe('image/png');
  expect(image.headers.get('cache-control')).toContain('no-store');
  expect(new Uint8Array(await image.arrayBuffer())).toEqual(new Uint8Array([1, 2, 3]));
  const missing = await api('avatar', { account, address: 'someone@gmail.com' });
  expect(missing.status).toBe(404);
});

it('wakes a native client on a second client write and on every reconnect', async () => {
  expect((await api('changes', {}, { server: '' })).status).toBe(412);
  const response = await api('changes');
  expect(response.headers.get('content-type')).toBe('text/event-stream');
  expect(response.headers.get('cache-control')).toContain('no-store');
  const reader = response.body!.pipeThrough(new TextDecoderStream()).getReader();
  try {
    expect((await reader.read()).value).toBe('data: all\n\n');
    createNote(db, { title: 'Updated from another client' });
    expect((await reader.read()).value).toBe('data: pim\n\n');
  } finally {
    await reader.cancel();
  }
  markDeleted(db, account, [original.id]);
  const next = (await api('changes')).body!.pipeThrough(new TextDecoderStream()).getReader();
  try {
    expect((await next.read()).value).toBe('data: all\n\n');
  } finally {
    await next.cancel();
  }
});

it('reports the unread badge count separately from the saved mail window', async () => {
  upsertEmails(db, account, [
    { ...original, id: 'second-message', date: '2026-12-01T05:00:00Z' },
    { ...original, id: 'outside-window', threadId: 'older', date: '2026-12-01T03:00:00Z' },
  ]);
  db.exec("UPDATE emails SET importance = 'important'");
  const manifest = await (await api('manifest', { limit: 1 })).json();
  expect(manifest.threads).toHaveLength(2);
  expect(manifest.unreadUsefulCount).toBe(4);
});

it('returns frequent mail domains for the selected account without deleted addresses', async () => {
  upsertEmails(db, account, [
    { ...original, id: 'outside', from: 'Alex <alex@work.org>', to: 'editor@work.org' },
    { ...original, id: 'deleted', from: 'old@removed.org' },
  ]);
  upsertEmails(db, second, [{ ...original, id: 'other', from: 'other@personal.org' }]);
  markDeleted(db, account, ['deleted']);
  expect(await (await api('domains', { account: second })).json()).toEqual({
    domains: ['example.com', 'personal.org'],
  });
  expect(await (await api('domains')).json()).toEqual({
    domains: ['example.com', 'work.org', 'personal.org'],
  });
  expect((await api('domains', { account: '' })).status).toBe(400);
  expect(calls).toHaveLength(0);
});

it('keeps a window per folder and account and returns only safe, complete message fields', async () => {
  upsertEmails(db, account, [
    {
      id: 'sent',
      threadId: 'thread',
      date: '2026-12-02T00:00:00Z',
      labels: ['SENT'],
      bodyText: 'Thanks\n\n> old',
    },
    { id: 'star', labels: ['STARRED'] },
    { id: 'recent', date: '2026-12-19T00:00:00Z', labels: ['INBOX'] },
    { id: 'gone', labels: ['TRASH'] },
    { id: 'old', date: '2020-01-01T00:00:00Z', labels: [] },
  ]);
  const response = await api('manifest', { limit: 1 }, { server: '' });
  expect(response.status).toBe(200);
  const manifest = await response.text();
  expect(JSON.parse(manifest).accounts.map((item: { hasOlder: boolean }) => item.hasOlder)).toEqual(
    [true, false]
  );
  expect(mailManifest(db, 10, []).accounts.every((item) => !item.hasOlder)).toBeTrue();
  expect(manifest).not.toContain('private-');
  expect(manifest).not.toContain('Review');
  expect(manifest).toContain('m:star');
  expect(manifest).toContain('m:recent');
  expect(manifest).not.toContain('m:old');
  expect(manifest).not.toContain('m:gone');
  expect(
    mailManifest(db, 1, [{ account, key: 'm:old' }]).threads.some((item) => item.id.key === 'm:old')
  ).toBeTrue();
  const threads = await (
    await api('threads', { ids: [id, { account: second, key: id.key }] })
  ).json();
  expect(threads.threads[0].messages.map((item: { id: string }) => item.id)).toEqual([
    'original',
    'sent',
  ]);
  expect(threads.threads[0].messages[0]).toMatchObject({
    replyTo: 'r@example.com',
    replyCc: 'b@example.com',
    body: 'Review it (https://example.com)',
  });
  expect(threads.threads[0].messages[1]).toMatchObject({ body: 'Thanks', quote: '> old' });
  expect(threads.threads[1].messages[0].subject).toBe('Private to account two');
  expect(threads.threads[0].messages[0].bodyHtml).toBe(original.bodyHtml);
  expect(threads.threads[0].messages[0].body).not.toContain('tracking.invalid');
  expect(JSON.stringify(threads)).not.toContain('hidden');
});

it('scopes importance rules to one account and uses web suggestions, matching and validation', async () => {
  const scope = { account, source: { key: id.key, message: original.id } };
  const rule = { kind: 'domain', pattern: ' @EXAMPLE.COM ', importance: 'other' };
  const save = { action: 'save', ...scope, rule };
  const initial = await (await api('importance', { action: 'list', ...scope })).json();
  expect(initial).toEqual({
    account,
    rules: [],
    matched: null,
    suggestions: {
      sender: 'a@example.com',
      domain: 'example.com',
      subject: original.subject,
      importance: 'important',
    },
  });
  for (const invalid of [
    { kind: 'subject', pattern: '[' },
    { kind: 'sender', pattern: 'no address' },
    { pattern: 'invalid' },
    { importance: 'none' },
    { kind: 'bad' },
  ]) {
    expect((await api('importance', { ...save, rule: { ...rule, ...invalid } })).status).toBe(400);
  }
  expect((await api('importance', { ...save, account: 'missing' })).status).toBe(404);
  expect(
    (await api('importance', { ...save, source: { ...scope.source, key: 't:wrong' } })).status
  ).toBe(404);
  const domain = await (await api('importance', save)).json();
  expect(domain.rules).toEqual([{ ...rule, id: domain.matched, pattern: 'example.com' }]);
  const sender = { kind: 'sender', pattern: 'A@example.com', importance: 'useful' };
  const result = await (await api('importance', { ...save, rule: sender })).json();
  expect(result.rules[1]).toEqual({ ...sender, id: result.matched, pattern: 'a@example.com' });
  expect(result.matched).not.toBe(domain.matched);
  const remove = { action: 'remove', account, rule: result.rules[1] };
  expect((await api('importance', { ...remove, account: second })).status).toBe(409);
  expect(await (await api('importance', { action: 'list', account: second })).json()).toEqual({
    account: second,
    rules: [],
  });
  const updated = await (
    await api('importance', { ...save, rule: { ...sender, importance: 'important' } })
  ).json();
  expect(updated.rules).toHaveLength(2);
  expect((await api('importance', remove)).status).toBe(409);
  expect(
    await (await api('importance', { ...remove, ...scope, rule: updated.rules[1] })).json()
  ).toEqual(domain);
  markDeleted(db, account, [original.id]);
  expect((await api('importance', save)).status).toBe(404);
  expect(calls).toHaveLength(0);
});

it('invalidates exactly the affected thread when a body, member, classification, snooze or attachment changes', () => {
  const version = () =>
    mailManifest(db, 5, []).threads.find((item) => item.id.account === account)!.version;
  const before = version();
  upsertEmails(db, account, [{ ...original, bodyHtml: '<p>Edited</p>' }]);
  const edited = version();
  expect(edited).not.toBe(before);
  expect(readThreads(db, [id])[0].messages[0]).toMatchObject({
    categoryConfidence: null,
    hasActionItem: null,
    actionItemProbability: null,
    hasReminder: null,
    reminderProbability: null,
  });
  saveClassification(db, account, original.id, {
    category: 'action',
    importance: 'important',
    hasActionItem: false,
    actionItemProbability: 0,
    hasReminder: true,
    reminderProbability: 0.76,
    model: 'test',
    categoryConfidence: 1,
    importanceConfidence: null,
    categoryProbabilities: {},
    importanceProbabilities: {},
  });
  const classified = version();
  expect(classified).not.toBe(edited);
  expect(readThreads(db, [id])[0].messages[0]).toMatchObject({
    categoryConfidence: 1,
    importanceConfidence: null,
    hasActionItem: false,
    actionItemProbability: 0,
    hasReminder: true,
    reminderProbability: 0.76,
  });
  const messageId = getEmailRowId(db, account, original.id)!;
  db.prepare(
    `INSERT INTO email_attachments(email_id, part_id, filename, mime_type,created_at) VALUES (?, '1','file.pdf','application/pdf','today')`
  ).run(messageId);
  const attached = version();
  expect(attached).not.toBe(classified);
  db.prepare(
    `INSERT INTO snoozes(account_email,thread_key,email_ids_json,wake_at,created_at) VALUES (?, ?, '[]', 100, 'today')`
  ).run(account, id.key);
  expect(version()).not.toBe(attached);
  const other = readThreads(db, [{ account: second, key: id.key }])[0];
  expect(other.version).toBe(before);
  markDeleted(db, account, [original.id]);
  expect(mailManifest(db, 5, [id]).threads).toEqual([{ id: other.id, version: other.version }]);
});

it('preserves the server identity and detects updates from another database connection', () => {
  const dir = mkdtempSync(join(tmpdir(), 'email-check-native-sync-'));
  const path = join(dir, 'test.sqlite');
  const server = createDatabase(path);
  try {
    upsertEmails(server, account, [original]);
    installNativeSync(server);
    const before = mailManifest(server, 10, []);
    const sync = createDatabase(path);
    try {
      // A separate sync process opens the same file without using the native API.
      expect(mailManifest(server, 10, []).threads).toEqual(before.threads);
      changeEmailLabels(sync, account, [original.id], { removeLabelIds: ['UNREAD'] });
      createNote(sync, { title: 'Imported from another connection' });
    } finally {
      sync.close();
    }
    const updated = mailManifest(server, 10, []);
    expect(updated.libraryVersion).not.toBe(before.libraryVersion);
    expect(updated.threads[0].version).not.toBe(before.threads[0].version);
    expect(readThreads(server, [id])[0].messages[0].labels).toEqual(['INBOX']);
    const reopened = createDatabase(path);
    try {
      installNativeSync(reopened);
      const after = mailManifest(reopened, 10, []);
      expect(after.serverId).toBe(before.serverId);
      expect(after.threads).toEqual(updated.threads);
      expect(after.libraryVersion).toBe(updated.libraryVersion);
    } finally {
      reopened.close();
    }
  } finally {
    server.close();
    rmSync(dir, { recursive: true, force: true });
  }
});

it('updates cached reply-all recipients when the user connects another address', () => {
  const before = readThreads(db, [id])[0];
  expect(before.messages[0].replyCc).toBe('b@example.com');
  upsertAccount(db, { email: 'b@example.com' });
  const after = readThreads(db, [id])[0];
  expect(after.messages[0].replyCc).toBe('');
  expect(after.version).not.toBe(before.version);
  const manifest = mailManifest(db, 10, []);
  expect(manifest.threads.find((item) => item.id.account === account)?.version).toBe(after.version);
});

it('supports pages, archived search, folder queries and search errors', async () => {
  upsertEmails(db, account, [
    { id: 'other', subject: 'Approval for event', labels: [], date: '2026-11-30T00:00:00Z' },
  ]);
  const page = async (extra = {}) =>
    (await api('list', { account, view: 'all', limit: 1, ...extra })).json();
  expect((await page()).hasMore).toBeTrue();
  expect((await page({ offset: 1 })).threads[0].id.key).toBe('m:other');
  expect((await page({ search: 'approval in:archive' })).threads[0].id.key).toBe('m:other');
  expect((await api('list', { view: 'inbox', search: '"unfinished' })).status).toBe(400);
});

it('refreshes the offline address book, notes and reminders after changes', async () => {
  const version = () => mailManifest(db, 1, []).libraryVersion;
  const before = version();
  replaceContacts(db, account, [
    { resourceName: 'one', emails: [second], phones: [], displayName: 'Tess', organization: null },
  ]);
  const afterContact = version();
  expect(afterContact).not.toBe(before);
  createNote(db, { title: 'Test note' });
  createTodo(db, { title: 'Test reminder' });
  const library = await (await api('library')).json();
  expect(library.version).not.toBe(afterContact);
  expect(library.contacts[0].emails).toEqual([second]);
  expect(library.notes[0].title).toBe('Test note');
  expect(library.todos[0].title).toBe('Test reminder');
});

it('scopes a queued action to the messages present offline and ignores a replay after another device acts', async () => {
  const command = { id: randomUUID(), thread: id, messages: ['original'], action: 'archive' };
  upsertEmails(db, account, [{ id: 'late', threadId: 'thread', labels: ['INBOX'] }]);
  expect((await api('change', { ...command, messages: ['original', 'missing'] })).status).toBe(409);
  expect(calls).toHaveLength(0);
  expect((await api('change', command)).status).toBe(200);
  expect(calls).toHaveLength(1);
  expect(calls[0]).toEndWith('/original/modify');
  const thread = readThreads(db, [id])[0];
  expect(thread.messages.find((item) => item.id === 'late')!.labels).toContain('INBOX');
  expect(readThreads(db, [{ ...id, account: second }])[0].messages[0].labels).toContain('INBOX');
  upsertEmails(db, account, [original]);
  expect((await api('change', command)).status).toBe(200);
  expect(calls).toHaveLength(1);
  expect((await api('change', { ...command, action: 'delete' })).status).toBe(409);
});

it('retries only unfinished messages after a partial Gmail error', async () => {
  upsertEmails(db, account, [{ id: 'late', threadId: 'thread', labels: ['INBOX'] }]);
  const command = {
    id: randomUUID(),
    thread: id,
    messages: ['original', 'late'],
    action: 'delete',
  };
  google = (async (_account, url) => {
    calls.push(url);
    if (calls.length === 2) throw new Error('private-google-diagnostics');
    return {};
  }) as typeof googleApiRequest;
  const failed = await api('change', command);
  expect(failed.status).toBe(502);
  expect(await failed.text()).not.toContain('private-google-diagnostics');
  expect(await (await api('change', command)).json()).toEqual({ thread: null });
  expect(calls.map((url) => url.split('/').at(-2))).toEqual(['original', 'late', 'late']);
});

it.each([
  ['archive', 403, 'userRateLimitExceeded'],
  ['delete', 429, 'Too many requests'],
] as const)('keeps a rate-limited %s pending for that account', async (action, status, message) => {
  upsertEmails(db, account, [{ ...original, id: 'next', threadId: 'next' }]);
  upsertAccount(db, { email: second, refreshToken: 'private-refresh' });
  let rateLimited = true;
  google = (async (target, url) => {
    calls.push(url);
    if (rateLimited && target.email === account) throw new GoogleApiError(message, status, 60_000);
    return {};
  }) as typeof googleApiRequest;

  const command = { id: randomUUID(), thread: id, messages: ['original'], action };
  const limited = await api('change', command);
  expect(limited.status).toBe(429);
  expect(limited.headers.get('retry-after')).toBe('60');
  expect(readThreads(db, [id])[0].messages[0].labels).toContain('INBOX');
  const receipt = db.prepare('SELECT id FROM native_receipts WHERE id = ?');
  expect(receipt.all(command.id)).toEqual([]);

  expect((await api('change', command)).status).toBe(429);
  const next = { id: randomUUID(), thread: { account, key: 't:next' }, messages: ['next'], action };
  expect((await api('change', next)).status).toBe(429);
  expect(calls).toHaveLength(1);

  const other = { ...command, id: randomUUID(), thread: { ...id, account: second } };
  expect((await api('change', other)).status).toBe(200);
  expect(calls).toHaveLength(2);

  rateLimited = false;
  const clock = spyOn(Date, 'now').mockReturnValue(Date.now() + 60_000);
  try {
    expect((await api('change', command)).status).toBe(200);
    expect(receipt.all(command.id)).toEqual([{ id: command.id }]);
    expect(calls).toHaveLength(3);
  } finally {
    clock.mockRestore();
  }
});

it('still reports a Gmail permission failure as a conflict', async () => {
  google = (async () => {
    throw new GoogleApiError('Insufficient permissions', 403);
  }) as typeof googleApiRequest;
  const result = await api('change', {
    id: randomUUID(),
    thread: id,
    messages: ['original'],
    action: 'archive',
  });
  expect(result.status).toBe(409);
  expect(result.headers.get('retry-after')).toBeNull();
});

it('requires the matching account and message to download an attachment', async () => {
  upsertEmails(
    db,
    account,
    [
      {
        ...original,
        attachments: [
          {
            partId: '1',
            filename: 'doc.txt',
            contentId: 'part@example.com',
            mimeType: 'text/plain',
            size: 5,
            inline: false,
            gmailAttachmentId: 'part',
          },
        ],
      },
    ],
    { downloadAttachments: false }
  );
  const file = readThreads(db, [id])[0].messages[0].attachments[0];
  expect(file.contentId).toBe('part@example.com');
  const payload = { account, message: 'original', id: file.id };
  expect((await api('attachment', { ...payload, account: second })).status).toBe(404);
  expect((await api('attachment', { ...payload, message: 'missing' })).status).toBe(404);
  // A removed file streams from Gmail without writing to the server file store.
  db.prepare("UPDATE email_attachments SET removed_at = 'today' WHERE id = ?").run(file.id);
  google = (async () => ({
    data: Buffer.from('hello').toString('base64url'),
  })) as typeof googleApiRequest;
  expect(await (await api('attachment', payload)).text()).toBe('hello');
  markDeleted(db, account, ['original']);
  expect((await api('attachment', payload)).status).toBe(404);
});

const message = {
  account,
  mode: 'reply',
  source: 'original',
  to: 'r@example.com',
  cc: '',
  bcc: '',
  subject: 'Re: Owner approval',
  text: 'Thank you <team>',
};

it('edits a web reply in place, round-trips files, and protects newer web changes', async () => {
  const sourceEmailId = getEmailRowId(db, account, original.id)!;
  const draft = await createDraft(db, { mode: 'reply', sourceEmailId });
  const rich = saveDraft(db, draft.id, draft.version, {
    ...draft,
    html: '<p><strong>Blue</strong></p>',
    text: 'Blue',
  });
  const first = addDraftAttachment(
    db,
    draft.id,
    rich.version,
    'spec.txt',
    'text/plain',
    Buffer.from('spec')
  );
  const empty = await (await api('drafts', { action: 'list', account: second })).json();
  expect(empty.drafts).toEqual([]);
  const list = await (await api('drafts', { action: 'list', account })).json();
  expect(list.drafts[0]).toMatchObject({
    id: draft.id,
    account,
    version: first.version,
    fileCount: 1,
  });
  expect(list.drafts[0].html).toBeUndefined();
  const open = { action: 'open', id: draft.id, account };
  expect((await api('drafts', { ...open, account: second })).status).toBe(404);
  const { mail } = await (await api('drafts', open)).json();
  expect(mail).toMatchObject({
    account,
    mode: 'reply',
    source: original.id,
    text: 'Blue',
    html: rich.html,
  });
  expect(mail.files[0]).toMatchObject({ onServer: true, size: 4, filename: 'spec.txt' });
  const file = { action: 'file', id: draft.id, version: mail.version, file: mail.files[0].id };
  expect(await (await api('drafts', file)).json()).toEqual({
    data: Buffer.from('spec').toString('base64'),
  });
  expect((await api('drafts', { ...file, file: randomUUID() })).status).toBe(404);
  const upload = { id: randomUUID(), filename: 'proof.txt', mimeType: 'text/plain', data: 'SGk=' };
  const edit = {
    action: 'save',
    requestId: randomUUID(),
    mail: {
      ...mail,
      files: [...mail.files, upload],
      text: 'Blue proof',
      html: '<p><strong>Blue</strong> proof</p><script>bad()</script>',
    },
  };
  for (const invalid of [
    { source: 'wrong' },
    { account: second },
    { files: [...mail.files, ...mail.files] },
    { files: [upload, { id: randomUUID(), onServer: true }] },
    { files: [{ ...upload, data: undefined }] },
  ]) {
    expect((await api('drafts', { ...edit, mail: { ...edit.mail, ...invalid } })).ok).toBe(false);
    expect(getDraft(db, draft.id)).toEqual(first);
  }
  const saved = await (await api('drafts', edit)).json();
  expect(await (await api('drafts', edit)).json()).toEqual(saved);
  expect(saved.mail.html).toBe('<p><strong>Blue</strong> proof</p>');
  expect(saved.mail.files.map((item: { id: string }) => item.id)).toEqual([
    mail.files[0].id,
    upload.id,
  ]);
  expect((await api('drafts', file)).status).toBe(409);
  expect(
    (await api('drafts', { action: 'discard', id: mail.id, version: mail.version })).status
  ).toBe(409);
  const web = getDraft(db, mail.id);
  expect(web.sourceEmailId).toBe(sourceEmailId);
  const queued = await queueDraft(db, mail.id, web.version, 10);
  const raw = db.prepare('SELECT raw_message FROM email_drafts WHERE id = ?').get(mail.id)!;
  const mime = await simpleParser(Buffer.from(raw.raw_message as Uint8Array));
  expect(mime.html).toContain(saved.mail.html);
  expect(mime.text).toContain('Blue proof');
  expect(mime.inReplyTo).toBe('<message@example.com>');
  expect(mime.attachments.map((item) => item.content.toString())).toEqual(['spec', 'Hi']);
  expect((await api('drafts', edit)).status).toBe(409);
  expect(getDraft(db, mail.id)).toEqual(queued);
  const undone = undoQueuedDraft(db, mail.id, queued.version);
  const newer = saveDraft(db, mail.id, undone.version, { ...undone, subject: 'Changed on web' });
  expect((await api('drafts', { ...edit, requestId: randomUUID(), mail: saved.mail })).status).toBe(
    409
  );
  expect(getDraft(db, mail.id)).toEqual(newer);
  const update = {
    ...edit,
    requestId: randomUUID(),
    mail: { ...saved.mail, version: newer.version, files: [saved.mail.files[1]] },
  };
  const updated = await (await api('drafts', update)).json();
  expect(updated.mail.files).toHaveLength(1);
  expect(
    (await api('drafts', { action: 'discard', id: mail.id, version: updated.mail.version })).ok
  ).toBeTrue();
  expect((await api('drafts', open)).status).toBe(404);
  expect(db.prepare('SELECT count(*) AS n FROM draft_attachments').get()!.n).toBe(0);
});

it('shares a native draft once, guards queue and undo by version, and protects uncertain delivery', async () => {
  const mail = { ...message, id: randomUUID(), html: '<p><i>Thank you</i></p>' };
  const save = { action: 'save', requestId: randomUUID(), mail };
  const saved = await (await api('drafts', save)).json();
  expect(saved.mail.html).toBe(mail.html);
  expect(await (await api('drafts', save)).json()).toEqual(saved);
  const queue = {
    action: 'queue',
    id: mail.id,
    version: saved.mail.version,
    confirmed: true,
    requestId: randomUUID(),
  };
  expect((await api('drafts', { ...queue, confirmed: false })).status).toBe(400);
  const queued = await (await api('drafts', queue)).json();
  expect(queued.status).toBe('queued');
  expect(await (await api('drafts', queue)).json()).toEqual(queued);
  expect((await api('drafts', { ...queue, requestId: randomUUID() })).status).toBe(409);
  expect(
    (await api('drafts', { action: 'undo', id: mail.id, version: queue.version })).status
  ).toBe(409);
  expect(
    (await api('drafts', { action: 'undo', id: mail.id, version: queued.version })).ok
  ).toBeTrue();
  expect((await (await api('drafts', queue)).json()).status).toBe('draft');
  const again = { ...queue, requestId: randomUUID(), version: getDraft(db, mail.id).version };
  const next = await (await api('drafts', again)).json();
  await sendNextDraft(db, google, next.sendAt + 1);
  const unknown = getDraft(db, mail.id);
  expect(unknown.status).toBe('uncertain');
  expect((await (await api('drafts', again)).json()).status).toBe('uncertain');
  const target = { id: mail.id, version: unknown.version };
  expect((await api('drafts', { ...target, action: 'recover' })).status).toBe(400);
  expect((await api('drafts', { ...target, action: 'check' })).status).toBe(400);
  expect((await api('drafts', { ...target, action: 'recover', checkedSent: true })).ok).toBeTrue();
  expect(getDraft(db, mail.id).status).toBe('draft');
  expect(calls.filter((url) => url.endsWith('/send'))).toHaveLength(1);
});

it('applies HTML sanitization and the plain fallback to local sends', async () => {
  const input = {
    ...message,
    id: randomUUID(),
    html: '<ol><li>Thanks</li></ol><script>bad()</script>',
  };
  expect((await api('submit', input)).ok).toBeTrue();
  const draft = getDraft(db, input.id);
  expect(draft.text).toBe(message.text);
  expect(draft.html).toBe('<ol><li>Thanks</li></ol>');
});

it('queues exactly one send when both editors confirm the same version', async () => {
  const input = { ...message, id: randomUUID(), html: '<p>Review</p>' };
  const { mail } = await (
    await api('drafts', { action: 'save', requestId: randomUUID(), mail: input })
  ).json();
  const queue = {
    action: 'queue',
    id: mail.id,
    version: mail.version,
    requestId: randomUUID(),
    confirmed: true,
  };
  const [web, native] = await Promise.allSettled([
    queueDraft(db, mail.id, mail.version, 10),
    api('drafts', queue),
  ]);
  expect(native.status).toBe('fulfilled');
  const nativeWon = native.status === 'fulfilled' && native.value.ok;
  expect(nativeWon).toBe(web.status === 'rejected');
  const queued = getDraft(db, mail.id);
  expect(queued.status).toBe('queued');
  expect(queued.version).toBe(mail.version + 1);
  const send = (async (_account, url) => {
    calls.push(url);
    return { id: 'sent' };
  }) as typeof googleApiRequest;
  await sendNextDraft(db, send, queued.sendAt! + 1);
  await api('drafts', queue);
  expect(await sendNextDraft(db, send, queued.sendAt! + 2)).toBeFalse();
  expect(getDraft(db, mail.id).status).toBe('sent');
  expect(calls).toHaveLength(1);
});

it('queues a send once, supports undo, and never resends on replay', async () => {
  const input = { ...message, id: randomUUID() };
  const submitted = await (await api('submit', input)).json();
  expect(submitted.status).toBe('queued');
  expect(await (await api('submit', input)).json()).toEqual(submitted);
  expect(getDraft(db, input.id).html).toContain('&lt;team&gt;');
  expect((await api('submit', { ...input, text: 'changed' })).status).toBe(409);
  expect(await (await api('undo', { id: input.id })).json()).toMatchObject({ status: 'draft' });
  expect(await (await api('submit', input)).json()).toMatchObject({ status: 'draft' });
  expect(getDraft(db, input.id).status).toBe('draft');
  expect(calls).toHaveLength(0);
});

it('does not let an old device undo a newer send from the web', async () => {
  const input = { ...message, id: randomUUID() };
  expect((await api('submit', input)).ok).toBeTrue();
  const initial = getDraft(db, input.id);
  const undone = undoQueuedDraft(db, input.id, initial.version);
  const edited = saveDraft(db, input.id, undone.version, { ...undone, subject: 'Revised on web' });
  const queued = await queueDraft(db, input.id, edited.version, 10);
  // A retry after a lost response cannot transfer the old send receipt to this send.
  await api('submit', input);
  expect((await api('undo', { id: input.id })).status).toBe(409);
  db.prepare('UPDATE native_receipts SET result_id = NULL WHERE id = ?').run(input.id);
  expect((await api('undo', { id: input.id })).status).toBe(409);
  expect(getDraft(db, input.id)).toEqual(queued);
  expect(
    (await api('drafts', { action: 'undo', id: input.id, version: queued.version })).ok
  ).toBeTrue();
});

it('preserves uncertain delivery and does not silently retry Gmail', async () => {
  const input = { ...message, id: randomUUID() };
  const submitted = await (await api('submit', input)).json();
  await sendNextDraft(db, google, submitted.sendAt + 1);
  expect(await (await api('submit', input)).json()).toMatchObject({ status: 'uncertain' });
  expect(await (await api('delivery', { ids: [input.id] })).json()).toEqual({
    deliveries: [{ id: input.id, status: 'uncertain', sendAt: submitted.sendAt }],
  });
  expect(calls).toHaveLength(1);
  expect((await api('submit', { ...input, id: randomUUID(), to: 'bad-address' })).status).toBe(400);
  expect(db.prepare('SELECT count(*) AS n FROM email_drafts').get()!.n).toBe(1);
});

it('snoozes and restores only the selected inbox messages, even with a later reply', async () => {
  const wakeAt = Date.now() + 300_000;
  const command = {
    id: randomUUID(),
    thread: id,
    action: 'snooze',
    wakeAt,
    messages: ['original', 'archived'],
  };
  upsertEmails(db, account, [
    { id: 'late', threadId: 'thread', labels: ['INBOX'] },
    { id: 'archived', threadId: 'thread', labels: [] },
  ]);
  expect((await api('change', { ...command, wakeAt: undefined })).status).toBe(400);
  expect((await api('change', { ...command, action: 'archive' })).status).toBe(400);
  const { thread } = await (await api('change', command)).json();
  expect(thread.wakeAt).toBe(wakeAt);
  expect(thread.snoozedMessages).toEqual(['original']);
  expect((await api('change', command)).status).toBe(200);
  expect(calls).toHaveLength(1);
  const undo = { ...command, id: randomUUID(), action: 'unsnooze' };
  expect((await api('change', { ...undo, wakeAt: wakeAt + 1 })).status).toBe(409);
  expect(calls).toHaveLength(1);
  const restored = await (await api('change', undo)).json();
  expect(restored.thread.wakeAt).toBeNull();
  expect(calls.map((url) => url.split('/').at(-2))).toEqual(['original', 'original']);
  const inbox = readThreads(db, [id])[0].messages.filter((item) => item.labels.includes('INBOX'));
  expect(inbox.map((item) => item.id).sort()).toEqual(['late', 'original']);
  expect((await api('change', command)).status).toBe(200);
  expect(calls).toHaveLength(2);
  const expired = { ...command, id: randomUUID(), wakeAt: Date.now() - 1 };
  expect((await api('change', expired)).status).toBe(200);
  expect(calls).toHaveLength(2);
  expect(readThreads(db, [id])[0].wakeAt).toBeNull();
});

it('keeps a wake time for every successful snooze after a partial provider failure', async () => {
  const wakeAt = Date.now() + 300_000;
  upsertEmails(db, account, [{ id: 'next', threadId: 'thread', labels: ['INBOX'] }]);
  const command = {
    id: randomUUID(),
    thread: id,
    action: 'snooze',
    wakeAt,
    messages: ['original', 'next'],
  };
  google = (async (_account, url) => {
    calls.push(url);
    if (calls.length === 2) throw new Error('network offline');
    return {};
  }) as typeof googleApiRequest;
  expect((await api('change', command)).status).toBe(502);
  const partial = readThreads(db, [id])[0];
  expect(partial.wakeAt).toBe(wakeAt);
  expect(partial.snoozedMessages).toEqual(['original']);
  expect((await api('change', command)).status).toBe(200);
  expect(calls.map((url) => url.split('/').at(-2))).toEqual(['original', 'next', 'next']);
  expect(readThreads(db, [id])[0].snoozedMessages.sort()).toEqual(['next', 'original']);
});

it('stores file bytes in the queued message exactly once and validates metadata before writing', async () => {
  const content = Buffer.from([0, 250, 1, 2, 3, 100]);
  const file = {
    filename: 'Notes.pdf',
    mimeType: 'application/pdf',
    data: content.toString('base64'),
  };
  const input = { ...message, id: randomUUID(), files: [file] };
  for (const invalid of [
    { data: 'not base64' },
    { filename: '../item' },
    { mimeType: 'text/plain\nBad' },
  ]) {
    expect((await api('submit', { ...input, files: [{ ...file, ...invalid }] })).status).toBe(400);
  }
  expect(db.prepare('SELECT count(*) AS n FROM email_drafts').get()!.n).toBe(0);
  expect((await api('submit', input)).status).toBe(200);
  expect((await api('submit', input)).status).toBe(200);
  expect(getDraft(db, input.id).attachments).toHaveLength(1);
  const row = db.prepare('SELECT content FROM draft_attachments WHERE draft_id = ?').get(input.id)!;
  expect(Buffer.from(row.content as Uint8Array)).toEqual(content);
  const mime = db.prepare('SELECT raw_message FROM email_drafts WHERE id = ?').get(input.id)!;
  expect(Buffer.from(mime.raw_message as Uint8Array).toString()).toContain(file.data);
  expect((await api('submit', { ...input, files: [{ ...file, data: 'YWJj' }] })).status).toBe(409);
  expect((await api('submit', { ...input, id: randomUUID(), to: 'bad-address' })).status).toBe(400);
  expect(db.prepare('SELECT count(*) AS n FROM draft_attachments').get()!.n).toBe(1);
});

function edit(
  change: unknown,
  requestId = randomUUID(),
  version = mailManifest(db, 1, []).libraryVersion
) {
  return api('organizer', { change, id: requestId, version });
}

it('saves note edits once, rejects stale copies, and keeps items when a category is deleted', async () => {
  const category = await (await edit({ action: 'createCategory', name: 'Projects' })).json();
  const categoryId = category.itemId;
  expect(category.categories).toEqual([{ id: categoryId, name: 'Projects' }]);
  const rename = {
    action: 'renameCategory',
    id: categoryId,
    previousName: 'Projects',
    name: 'Ideas',
  };
  expect((await (await edit(rename)).json()).categories[0].name).toBe('Ideas');
  expect((await edit(rename)).status).toBe(409);
  expect((await edit({ action: 'createCategory', name: 'ideas' })).status).toBe(400);
  const requestId = randomUUID();
  const create = { action: 'createNote', title: '', body: '# Draft', categoryId };
  const result = await (await edit(create, requestId)).json();
  const { id, createdAt, revision } = result.note;
  expect(result.library).toBeUndefined();
  expect(result.version).toBe(mailManifest(db, 1, []).libraryVersion);
  expect((await edit({ ...create, body: 'duplicate' }, requestId)).status).toBe(409);
  const update = {
    action: 'updateNote',
    id,
    createdAt,
    revision,
    title: 'Sketch',
    body: '**Important**',
    categoryId,
  };
  const changed = await (await edit(update)).json();
  expect(changed.note.revision).toBe(revision + 1);
  expect((await edit(update)).status).toBe(409);
  expect((await edit({ action: 'deleteNote', id, createdAt, revision })).status).toBe(409);
  const replay = await (await edit(create, requestId)).json();
  expect(replay.itemId).toBe(id);
  expect(replay.library.notes).toEqual([changed.note]);
  await edit({ action: 'createTodo', categoryId, title: 'File sketch' });
  const removed = await (
    await edit({ action: 'deleteCategory', id: categoryId, previousName: 'Ideas' })
  ).json();
  expect(removed.library.categories).toEqual([]);
  expect(removed.library.notes[0].categoryId).toBeNull();
  expect(removed.library.todos[0].categoryId).toBeNull();
  expect((await edit({ action: 'deleteNote', id, createdAt, revision: revision + 1 })).status).toBe(
    200
  );
  expect((await (await api('library')).json()).notes).toHaveLength(0);
});

it('preserves other edits, validates reminders, and links each to-do to the correct account', async () => {
  const source = { account: second, message: original.id };
  const create = {
    action: 'createTodo',
    title: 'Review',
    description: 'Details',
    source,
    dueDate: '2031-01-04',
    dueTime: '08:30',
  };
  const { todo } = await (await edit(create)).json();
  expect(todo.source).toEqual({ ...source, key: id.key });
  expect(todo.sourceEmailId).toBe(getEmailRowId(db, second, original.id));
  expect((await edit({ ...create, dueDate: null })).status).toBe(400);
  expect((await edit({ ...create, source: { account, message: 'gone' } })).status).toBe(409);
  const target = { id: todo.id, createdAt: todo.createdAt };
  const update = { action: 'updateTodo', ...target };
  const previous = mailManifest(db, 1, []).libraryVersion;
  const { todo: done } = await (await edit({ ...update, completed: true })).json();
  expect(done.completedAt).toBeTruthy();
  const stale = await (await edit({ ...update, title: 'Changed' }, randomUUID(), previous)).json();
  expect(stale.library.todos[0]).toMatchObject({
    ...target,
    title: 'Changed',
    completedAt: done.completedAt,
  });
  const { todo: reopened } = await (
    await edit({ ...update, categoryId: null, completed: false, dueDate: null })
  ).json();
  expect(reopened).toMatchObject({
    title: 'Changed',
    description: 'Details',
    completedAt: null,
    dueDate: null,
    dueTime: null,
  });
  const next = createTodo(db, { title: 'Next' });
  const move = { action: 'reorderTodos', categoryId: null, ids: [next.id, todo.id] };
  expect((await (await edit(move)).json()).todos.map((t: { id: number }) => t.id)).toEqual(
    move.ids
  );
  expect((await edit({ ...move, ids: [todo.id, todo.id] })).status).toBe(400);
  expect((await edit({ ...update, createdAt: 'different', completed: true })).status).toBe(409);
  expect((await edit({ action: 'deleteTodo', ...target })).status).toBe(200);
  expect((await (await api('library')).json()).todos).toHaveLength(1);
});

it('includes both time zone boundaries for a single local calendar day', async () => {
  const calendar = {
    calendarId: 'primary',
    summary: 'Home',
    timeZone: null,
    backgroundColor: null,
    selected: true,
  };
  const fields = {
    calendarId: 'primary',
    summary: 'Travel',
    description: null,
    location: null,
    allDay: false,
    status: 'confirmed',
    htmlLink: null,
    organizer: null,
    attendees: [],
    responseStatus: null,
  };
  replaceCalendars(
    db,
    account,
    [calendar],
    [
      {
        ...fields,
        eventId: 'east',
        startAt: '2050-01-01T23:10:00-11:00',
        endAt: '2050-01-01T23:20:00-11:00',
      },
      {
        ...fields,
        eventId: 'west',
        startAt: '2050-01-05T00:10:00+14:00',
        endAt: '2050-01-05T00:20:00+14:00',
      },
    ]
  );
  const range = await (await api('events', { start: '2050-01-03', end: '2050-01-04' })).json();
  expect(range.events.map((item: { eventId: string }) => item.eventId)).toEqual(['east', 'west']);
});

it('loads distant calendar ranges and requires confirmation before sending an invitation reply', async () => {
  const key = { account, calendarId: 'primary', eventId: 'remote' };
  const event = {
    ...key,
    summary: 'Review',
    description: null,
    location: null,
    startAt: '2050-01-04',
    endAt: '2050-01-05',
    allDay: true,
    status: 'confirmed',
    htmlLink: null,
    organizer: second,
    attendees: [account],
    responseStatus: 'needsAction',
  };
  replaceCalendars(
    db,
    account,
    [
      {
        calendarId: key.calendarId,
        summary: 'Mine',
        timeZone: null,
        backgroundColor: '#123456',
        selected: true,
      },
    ],
    [event, { ...event, eventId: 'cancelled', status: 'cancelled' }]
  );
  const library = await (await api('library')).json();
  expect(library.invitations.map((e: { eventId: string }) => e.eventId)).toEqual(['remote']);
  expect((await api('events', { start: '2050-01-03', end: '2051-01-01' })).status).toBe(400);
  expect((await api('events', { start: '2050-02-30', end: '2050-03-02' })).status).toBe(400);
  const range = await (await api('events', { start: '2050-01-03', end: '2050-01-10' })).json();
  expect(range.events).toHaveLength(1);
  expect(range.events[0]).toMatchObject({ eventId: 'remote', responseStatus: 'needsAction' });
  const reply = { ...key, action: 'respond', response: 'accepted' };
  expect((await api('invitation', reply)).status).toBe(400);
  expect(
    (await api('invitation', { ...reply, confirmed: true, calendarId: 'shared' })).status
  ).toBe(409);
  expect((await api('invitation', { ...key, action: 'ignore' })).status).toBe(200);
  const ignored = await (await api('library')).json();
  expect(ignored.version).not.toBe(library.version);
  expect(ignored.invitations).toHaveLength(0);
  expect(calls).toHaveLength(0);
  google = (async (_, url, options) => {
    calls.push(url);
    return {
      id: key.eventId,
      etag: 'v1',
      attendees: [
        {
          email: account,
          self: true,
          responseStatus: options?.method === 'PATCH' ? 'accepted' : 'needsAction',
        },
      ],
    };
  }) as typeof googleApiRequest;
  const sent = await (await api('invitation', { ...reply, confirmed: true })).json();
  expect(sent.event.responseStatus).toBe('accepted');
  expect(calls).toHaveLength(2);
});
