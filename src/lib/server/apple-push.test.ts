import { expect, test } from 'bun:test';
import { appleMailPayload } from './apple-push';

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
});
