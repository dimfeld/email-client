import type { DatabaseSync } from 'node:sqlite';
import { z } from 'zod';
import type { ChatStreamEvent } from '$lib/email-chat';
import { getEmail, listAccounts } from './db';
import { chatWithEmail, type ChatDependencies } from './email-chat';
import { getNote } from './notes';
import { getTodo } from './todos';

const id = z.number().int().positive();
const identifier = z.string().min(1).max(1024);
const conversation = z.object({
  account: identifier.nullish(),
  currentItem: z.object({ kind: z.enum(['note', 'todo']), id }).nullish(),
  messages: z
    .array(
      z.object({
        role: z.enum(['user', 'assistant']),
        content: z.string().trim().min(1),
      })
    )
    .min(1),
});
const webInput = conversation.extend({ currentMessageId: id.nullish() }).strict();
const nativeInput = conversation
  .extend({
    currentMessage: z
      .object({ account: identifier, key: identifier, message: identifier })
      .nullish(),
  })
  .strict();

const headers = {
  'cache-control': 'private, no-store, no-transform',
  'x-content-type-options': 'nosniff',
  'x-accel-buffering': 'no',
};
const invalid = (error: string) => Response.json({ error }, { status: 400, headers });

/** Both endpoints validate context before they start the same NDJSON stream. */
export function chatResponse(
  database: DatabaseSync,
  data: unknown,
  signal: AbortSignal,
  dependencies: ChatDependencies = {}
): Response {
  const result = (dependencies.nativeReferences ? nativeInput : webInput).safeParse(data);
  if (!result.success) return invalid('Send a question and a valid conversation.');
  const input = result.data;
  const { messages, currentItem } = input;
  const account = input.account ?? undefined;
  if (messages.at(-1)?.role !== 'user') return invalid('The last message must be a question.');
  if (account && !listAccounts(database).some((item) => item.email === account))
    return invalid('The selected account is not available.');

  let messageId = 'currentMessageId' in input ? (input.currentMessageId ?? undefined) : undefined;
  if ('currentMessage' in input && input.currentMessage) {
    const mail = input.currentMessage;
    if (account && mail.account !== account)
      return invalid('The open message is not in this account.');
    const row = database
      .prepare(`SELECT id FROM emails WHERE deleted_at IS NULL
      AND account_email = ? AND thread_key = ? AND gmail_id = ?`)
      .get(mail.account, mail.key, mail.message);
    if (!row && messages.length === 1) return invalid('The open message is not available.');
    messageId = row ? Number(row.id) : undefined;
  }
  if (messageId && currentItem) return invalid('Choose one message, note or to-do.');
  if (messages.length === 1) {
    if (messageId && !getEmail(database, messageId, account))
      return invalid('The open message is not available.');
    if (
      currentItem &&
      !(currentItem.kind === 'note'
        ? getNote(database, currentItem.id)
        : getTodo(database, currentItem.id))
    )
      return invalid('The open item is not available.');
  }

  const encoder = new TextEncoder();
  const model = new AbortController();
  let cleanup: () => void;
  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      const stop = () => {
        model.abort();
        controller.close();
      };
      cleanup = () => signal.removeEventListener('abort', stop);
      if (signal.aborted) {
        stop();
        return;
      }
      signal.addEventListener('abort', stop, { once: true });
      const send = (event: ChatStreamEvent) => {
        if (!model.signal.aborted) controller.enqueue(encoder.encode(JSON.stringify(event) + '\n'));
      };
      // Return from start immediately. A reader can cancel before the first token.
      void chatWithEmail(
        database,
        messages,
        account,
        model.signal,
        dependencies,
        messageId,
        (progress) => send({ type: 'progress', progress }),
        (text) => send({ type: 'answer-text', text }),
        currentItem ?? undefined
      )
        .then(
          (answer) => send({ type: 'answer', answer }),
          (error) => {
            // Provider errors may include request details and private diagnostics.
            const message = error instanceof Error ? error.message : '';
            const safe =
              message === 'Set OPENAI_API_KEY on the server to use email chat.' ||
              message ===
                'The answer included an unverified source. Please try the question again.';
            send({
              type: 'error',
              error: safe ? message : 'Email chat failed. Check the server and try again.',
            });
          }
        )
        .finally(() => {
          cleanup();
          if (!model.signal.aborted) controller.close();
        });
    },
    cancel() {
      cleanup();
      model.abort();
    },
  });
  return new Response(stream, {
    headers: { ...headers, 'content-type': 'application/x-ndjson; charset=utf-8' },
  });
}
