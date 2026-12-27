import { afterEach, beforeEach, expect, it } from 'bun:test';
import type { DatabaseSync } from 'node:sqlite';
import type { streamText } from 'ai';
import { readChatStream } from '$lib/chat-stream';
import type { ChatMessage } from '$lib/email-chat';
import { chatResponse } from '../chat-response';
import { createDatabase, getEmailRowId, markDeleted, upsertAccount, upsertEmails } from '../db';
import type { googleApiRequest } from '../google-api';
import { createNote } from '../notes';
import { createTodo } from '../todos';
import { handleNativeRequest } from './api';
import { installNativeSync, nativeState } from './schema';

let db: DatabaseSync;
const account = 'me@example.org';
const other = 'work@example.org';
const target = { account, key: 't:letter', message: 'mail' };
const question: ChatMessage = {
  role: 'user',
  content: 'Read this. Star it, save a note, and draft a reply.',
};
const input = { account, currentMessage: target, messages: [question] };
const toolContext = { toolCallId: 'mail-1', messages: [], context: {} };
type Options = Parameters<typeof streamText>[0];

beforeEach(() => {
  db = createDatabase(':memory:');
  for (const email of [other, account]) {
    upsertAccount(db, { email, refreshToken: 'fake' });
    upsertEmails(db, email, [
      {
        id: 'mail',
        threadId: 'letter',
        from: 'Sender <letter@example.org>',
        to: email,
        headers: { 'message-id': '<letter@example.org>' },
        subject: email === account ? 'Summer' : 'Winter',
        bodyText: 'The trip starts in July.',
        labels: ['INBOX'],
      },
    ]);
  }
  installNativeSync(db);
});
afterEach(() => db.close());

function call(
  data: unknown,
  mock: (options: Options) => unknown,
  signal?: AbortSignal,
  google?: typeof googleApiRequest
) {
  const request = new Request('http://localhost/api/v1/chat', {
    method: 'POST',
    body: JSON.stringify(data),
    signal,
    headers: {
      authorization: 'Bearer fixture',
      'content-type': 'application/json',
      'x-email-check-server': nativeState(db).serverId,
    },
  });
  return handleNativeRequest(request, 'chat', {
    database: db,
    token: 'fixture',
    google,
    chat: { apiKey: 'mock', stream: mock as typeof streamText, check: async () => true },
  });
}

it('shares web validation, rejects invalid scope and resolves the complete native message identity', async () => {
  let calls = 0;
  for (const data of [
    { ...input, account: 'unknown@example.org' },
    { ...input, account: other },
    { ...input, currentMessage: { ...target, key: 't:another' } },
    { ...input, currentMessage: { ...target, message: 'missing' } },
    { ...input, currentMessage: undefined, currentMessageId: 1 },
    { ...input, currentItem: { kind: 'note', id: 42 } },
    { messages: [question], currentItem: { kind: 'todo', id: 14 } },
    { messages: [{ role: 'assistant', content: 'Invalid' }] },
    { messages: [{ role: 'user', content: '  ' }] },
  ]) {
    expect((await call(data, () => calls++)).status).toBe(400);
  }
  markDeleted(db, account, [target.message]);
  expect((await call(input, () => calls++)).status).toBe(400);
  expect(calls).toBe(0);
  const signal = new AbortController().signal;
  const web = chatResponse(
    db,
    { account, currentMessageId: getEmailRowId(db, other, 'mail'), messages: [question] },
    signal
  );
  expect(web.status).toBe(400);
});

it('streams progress and cumulative text, returns only verified links and opens the actual agent draft', async () => {
  const id = getEmailRowId(db, account, 'mail')!;
  const hidden = getEmailRowId(db, other, 'mail')!;
  const calls: string[] = [];
  const google = (async (_account, url) => {
    calls.push(url);
    return {};
  }) as typeof googleApiRequest;
  const response = await call(
    input,
    (options) => {
      expect(options.instructions).toContain(`Message ${id} was open`);
      expect(options.instructions).toContain('Do not send email');
      expect(options.messages).toEqual(input.messages);
      const tools = options.tools!;
      expect(Object.keys(tools)).not.toContain('send');
      return {
        partialOutputStream: (async function* () {
          const toolCall = { toolCallId: 'read', toolName: 'read', input: { id } };
          await options.onToolExecutionStart?.({ toolCall } as never);
          const body = await tools.read.execute!({ id, offset: 0, length: 100 }, toolContext);
          await options.onToolExecutionEnd?.({
            toolCall,
            toolOutput: { type: 'tool-result', output: body },
          } as never);
          await expect(
            tools.createTodo.execute!(
              { title: 'Invalid', sourceEmailId: hidden },
              toolContext
            ) as Promise<unknown>
          ).rejects.toThrow('selected account');
          await tools.changeMessage.execute!({ id, action: 'star' }, toolContext);
          await tools.createNote.execute!(
            { title: 'Summer trip', body: 'In July', category: null },
            toolContext
          );
          await tools.createReplyDraft.execute!(
            { id, text: 'I can join.', replyAll: false },
            toolContext
          );
          yield { answer: 'July' };
          yield { answer: `July [${id}]` };
        })(),
        output: Promise.resolve({ answer: `July [${id}].`, sourceIds: [id] }),
      };
    },
    undefined,
    google
  );
  expect(response.headers.get('content-type')).toContain('application/x-ndjson');
  expect(response.headers.get('cache-control')).toContain('no-store');
  const updates: boolean[] = [],
    text: string[] = [];
  const answer = await readChatStream(
    response.body!,
    (progress) => updates.push(progress.done),
    (part) => text.push(part)
  );
  expect(updates).toEqual([false, true]);
  expect(text).toEqual(['July', `July [${id}]`]);
  expect(answer.references).toHaveLength(1);
  expect(answer.references[0]).toMatchObject({ id, target });
  expect(answer.sources[0]).toMatchObject({ id, account, subject: 'Summer' });
  expect(answer.actions.map((action) => action.kind)).toEqual(['message', 'note', 'draft']);
  expect(answer.actions[1].label).toContain('Summer trip');
  expect(calls).toHaveLength(1);
  expect(calls[0]).toEndWith('/mail/modify');
  const draft = db
    .prepare('SELECT * FROM email_drafts WHERE id = ?')
    .get(String(answer.actions[2].id))!;
  expect(draft.status).toBe('draft');
  expect(draft.source_email_id).toBe(id);
  expect(draft.body_html).toContain('<p>I can join.</p>');
});

it('keeps the selected organizer context for follow-up questions and uses the web event protocol', async () => {
  const note = createNote(db, { title: 'Trip' });
  const todo = createTodo(db, { title: 'Pack' });
  const history: ChatMessage[] = [
    question,
    { role: 'assistant', content: 'OK' },
    { role: 'user', content: 'When?' },
  ];
  for (const [kind, id] of [
    ['note', note.id],
    ['todo', todo.id],
  ] as const) {
    const response = await call(
      { account: null, messages: history, currentItem: { kind, id } },
      (options) => {
        expect(options.instructions).toContain(
          `${kind === 'note' ? 'Note' : 'To-do'} ${id} was open`
        );
        expect(options.messages).toEqual(history);
        return {
          partialOutputStream: [],
          output: Promise.resolve({ answer: 'Done', sourceIds: [] }),
        };
      }
    );
    expect((await readChatStream(response.body!, () => {})).answer).toBe('Done');
  }
  const currentMessageId = getEmailRowId(db, account, target.message)!;
  const web = chatResponse(
    db,
    { account, currentMessageId, messages: [question] },
    new AbortController().signal,
    {
      apiKey: 'mock',
      stream: ((options: Options) => {
        expect(options.instructions).toContain('Message ' + currentMessageId + ' was open');
        return {
          partialOutputStream: [{ answer: 'Web' }],
          output: Promise.resolve({ answer: 'Web answer', sourceIds: [] }),
        };
      }) as unknown as typeof streamText,
    }
  );
  expect((await readChatStream(web.body!, () => {})).answer).toBe('Web answer');
});

it('cancels the provider on either request abort or stream cancellation before the first token', async () => {
  for (const cancel of ['body', 'request']) {
    const abort = new AbortController();
    let cancelled = false;
    const response = await call(
      input,
      (options) => ({
        partialOutputStream: (async function* () {
          await new Promise<void>((resolve) =>
            options.abortSignal!.addEventListener('abort', () => {
              cancelled = true;
              resolve();
            })
          );
          yield { answer: 'Late text' };
        })(),
        output: Promise.resolve({ answer: 'Late answer', sourceIds: [] }),
      }),
      abort.signal
    );
    const reader = response.body!.getReader();
    if (cancel === 'request') abort.abort();
    else await reader.cancel();
    expect(cancelled).toBe(true);
    expect((await reader.read()).done).toBeTrue();
  }
});

it('does not disclose provider errors or create links for invented citations', async () => {
  const failed = await call(input, () => {
    throw new Error('private provider diagnostics');
  });
  const body = await failed.text();
  expect(body).toContain('"type":"error"');
  expect(body).not.toContain('private provider');
  const fake = await call(input, () => ({
    partialOutputStream: [],
    output: Promise.resolve({ answer: '[1]', sourceIds: [1] }),
  }));
  await expect(readChatStream(fake.body!, () => {})).rejects.toThrow('unverified source');
});
