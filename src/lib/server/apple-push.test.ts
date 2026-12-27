import { expect, test } from 'bun:test';
import { appleMailPayload, startAppleBadgeUpdates } from './apple-push';
import { createDatabase, markRead, upsertAccount, upsertEmails } from './db';

test('a burst shows the latest preview and opens the latest message', () => {
  const accountEmail = 'Mail@Example.com';
  const payload = JSON.parse(
    appleMailPayload(
      [
        { accountEmail, email: { id: 'first', snippet: 'Earlier message' } },
        {
          accountEmail,
          email: {
            id: 'latest',
            threadId: 'thread',
            from: 'Dana <dana@example.com>',
            subject: 'Meeting',
            snippet: 'See you\n tomorrow.',
          },
        },
      ],
      'server'
    )
  );
  expect(payload.aps.alert).toEqual({
    title: 'Dana',
    subtitle: 'Meeting',
    body: 'See you tomorrow.\n+1 more new messages',
  });
  expect(payload).toMatchObject({
    account: 'mail@example.com',
    key: 't:thread',
    message: 'latest',
    serverId: 'server',
  });
  expect(payload.aps.category).toBe('mail-triage');
  expect(new Set(Object.values(payload.actionIds)).size).toBe(4);
  expect(payload.sender).toBeUndefined();
});

test('a single alert identifies a sender only when Gmail reports aligned DMARC', () => {
  const from = 'Dana <dana@example.com>';
  const payload = (result: string) =>
    JSON.parse(
      appleMailPayload(
        [
          {
            accountEmail: 'me@example.com',
            email: { id: 'mail', from, headers: { 'authentication-results': result } },
          },
        ],
        'server'
      )
    );
  expect(
    payload('mx.google.com; dkim=pass; dmarc=pass (p=NONE) header.from=example.com')
  ).toMatchObject({ sender: 'dana@example.com', aps: { 'mutable-content': 1 } });
  expect(payload('mx.google.com; dmarc=pass header.from=another.example').sender).toBeUndefined();
  expect(payload('unknown.example; dmarc=pass header.from=example.com').sender).toBeUndefined();
});

test('badge updates count unread inbox messages across accounts and clear at zero', async () => {
  const db = createDatabase(':memory:');
  const account = 'one@example.com';
  const otherAccount = 'two@example.com';
  for (const email of [account, otherAccount]) {
    upsertAccount(db, { email, refreshToken: 'token', subscription: 'subscription' });
  }
  const inbox = ['INBOX', 'UNREAD'];
  upsertEmails(db, account, [
    { id: 'important', threadId: 'same', labels: inbox },
    { id: 'useful', threadId: 'same', labels: inbox },
    { id: 'read', labels: ['INBOX'] },
    { id: 'archived', labels: ['UNREAD'] },
    { id: 'trashed', labels: [...inbox, 'TRASH'] },
    { id: 'other', labels: inbox },
    { id: 'unclassified', labels: inbox },
  ]);
  upsertEmails(db, otherAccount, [{ id: 'useful', labels: inbox }]);
  db.exec(`UPDATE emails SET importance = CASE gmail_id
    WHEN 'important' THEN 'important'
    WHEN 'other' THEN 'other'
    WHEN 'unclassified' THEN NULL
    ELSE 'useful' END`);

  let received: (count: number) => void;
  const nextCount = () =>
    new Promise<number>((resolve) => {
      received = resolve;
    });
  const initial = nextCount();
  const close = startAppleBadgeUpdates(
    db,
    async (_db, count) => {
      received(count);
      return true;
    },
    0
  );
  try {
    expect(await initial).toBe(3);
    const reduced = nextCount();
    markRead(db, account, ['important', 'useful']);
    expect(await reduced).toBe(1);
    const cleared = nextCount();
    markRead(db, otherAccount, ['useful']);
    expect(await cleared).toBe(0);
  } finally {
    close();
    db.close();
  }
});
