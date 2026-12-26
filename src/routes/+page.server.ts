import { fail, type RequestEvent } from '@sveltejs/kit';
import { applyGmailBulkThreadAction, applyGmailThreadAction } from '$lib/server/gmail-actions';
import { cancelSnooze, snoozeThread, snoozeWorker } from '$lib/server/snooze';
import {
  getDatabase,
  getEmail,
  getThreadActionTargets,
  ignoreCalendarInvite,
  listAccounts,
  saveImportanceRule,
  saveRemoteImageRule,
} from '$lib/server/db';
import { senderAddress, senderDomain } from '$lib/remote-images';
import { normalizeImportanceRule } from '$lib/importance-rules';
import type { BulkThreadItem, GmailMessageAction } from '$lib/server/gmail-actions';
import type { Actions } from './$types';

// The messages that an Undo reverses. Null when the field is missing or invalid.
function undoIds(fields: FormData): number[] | null {
  try {
    const parsed: unknown = JSON.parse(String(fields.get('succeededIds') ?? 'null'));
    return Array.isArray(parsed) && parsed.every((item) => Number.isInteger(item) && item > 0)
      ? parsed
      : null;
  } catch {
    return null;
  }
}

function messageAccount(database: ReturnType<typeof getDatabase>, emailId: number) {
  const email = getEmail(database, emailId);
  return email && listAccounts(database).find((item) => item.email === email.accountEmail);
}

async function changeMessage({ request }: RequestEvent, action: GmailMessageAction) {
  const fields = await request.formData();
  const emailId = Number(fields.get('id'));
  if (!Number.isInteger(emailId) || emailId <= 0)
    return fail(400, { error: 'The message ID is invalid.' });

  const database = getDatabase();
  let succeededIds: number[] | undefined;
  if (action === 'unarchive' || action === 'undelete') {
    succeededIds = undoIds(fields) ?? undefined;
    if (!succeededIds)
      return fail(400, { error: 'Undo requires the messages changed by the original action.' });
  }
  const targets = getThreadActionTargets(database, emailId, action, succeededIds);
  if (!targets.length) return fail(404, { error: 'The thread is no longer available.' });
  const account = listAccounts(database).find((item) => item.email === targets[0].accountEmail);
  if (!account) return fail(404, { error: 'The email account is no longer available.' });

  try {
    const result = await applyGmailThreadAction(database, account, emailId, action, succeededIds);
    if (result.error && result.succeededIds.length === 0) return fail(502, { error: result.error });
    const messages: Record<GmailMessageAction, string> = {
      archive: 'Message archived.',
      delete: 'Message moved to Gmail Trash.',
      unarchive: 'Message moved back to the inbox.',
      undelete: 'Message restored from Gmail Trash.',
      markRead: 'Message marked as read.',
      markUnread: 'Message marked as unread.',
      star: 'Thread starred.',
      unstar: 'Thread unstarred.',
      markImportant: 'Message marked as important.',
      unmarkImportant: 'Message no longer marked as important.',
    };
    return {
      message: result.error
        ? `${result.succeededIds.length} of ${result.total} messages changed.`
        : messages[action],
      succeededIds: result.succeededIds,
      error: result.error,
    };
  } catch (error) {
    return fail(502, { error: error instanceof Error ? error.message : String(error) });
  }
}

const bulkActions = ['archive', 'delete', 'unarchive', 'undelete'] as const;

// The threads of a bulk action. Null when the field is missing or invalid. An Undo
// requires the messages that the original action changed.
function bulkItems(fields: FormData, undo: boolean): BulkThreadItem[] | null {
  const isId = (item: unknown) => Number.isInteger(item) && (item as number) > 0;
  try {
    const parsed: unknown = JSON.parse(String(fields.get('items') ?? 'null'));
    if (!Array.isArray(parsed) || parsed.length === 0) return null;
    const valid = parsed.every(
      (item) =>
        typeof item === 'object' &&
        item !== null &&
        isId(item.id) &&
        (undo
          ? Array.isArray(item.succeededIds) && item.succeededIds.every(isId)
          : item.succeededIds === undefined)
    );
    return valid
      ? parsed.map((item: BulkThreadItem) => ({ id: item.id, succeededIds: item.succeededIds }))
      : null;
  } catch {
    return null;
  }
}

export const actions: Actions = {
  ignoreInvite: async ({ request }) => {
    const fields = await request.formData();
    const account = String(fields.get('account') ?? '');
    const calendar = String(fields.get('calendar') ?? '');
    const event = String(fields.get('event') ?? '');
    if (
      !account ||
      !calendar ||
      !event ||
      !ignoreCalendarInvite(getDatabase(), account, calendar, event)
    )
      return fail(404, { error: 'This invitation is no longer available.' });
    return { message: 'Invitation hidden from the pending list.' };
  },
  archive: (event) => changeMessage(event, 'archive'),
  delete: (event) => changeMessage(event, 'delete'),
  unarchive: (event) => changeMessage(event, 'unarchive'),
  undelete: (event) => changeMessage(event, 'undelete'),
  // Archives, deletes, or undoes one of those for several threads in one request.
  bulkChange: async ({ request }) => {
    const fields = await request.formData();
    const action = bulkActions.find((item) => item === fields.get('action'));
    if (!action) return fail(400, { error: 'The action is invalid.' });
    const items = bulkItems(fields, action === 'unarchive' || action === 'undelete');
    if (!items) return fail(400, { error: 'The selected threads are invalid.' });
    try {
      return { results: await applyGmailBulkThreadAction(getDatabase(), items, action) };
    } catch (error) {
      return fail(502, { error: error instanceof Error ? error.message : String(error) });
    }
  },
  markRead: (event) => changeMessage(event, 'markRead'),
  star: (event) => changeMessage(event, 'star'),
  unstar: (event) => changeMessage(event, 'unstar'),
  snooze: async ({ request }) => {
    const fields = await request.formData();
    const emailId = Number(fields.get('id'));
    const until = Date.parse(String(fields.get('until') ?? ''));
    if (!Number.isInteger(emailId) || emailId <= 0)
      return fail(400, { error: 'The message ID is invalid.' });
    if (!Number.isFinite(until) || until <= Date.now())
      return fail(400, { error: 'Choose a snooze time in the future.' });
    const database = getDatabase();
    const account = messageAccount(database, emailId);
    if (!account) return fail(404, { error: 'The thread is no longer available.' });
    try {
      const result = await snoozeThread(database, account, emailId, until);
      if (result.total === 0) return fail(409, { error: 'The thread is not in the inbox.' });
      if (result.error && result.succeededIds.length === 0)
        return fail(502, { error: result.error });
      snoozeWorker().wake();
      return {
        message: result.error
          ? `${result.succeededIds.length} of ${result.total} messages snoozed.`
          : 'Thread snoozed.',
        succeededIds: result.succeededIds,
        error: result.error,
      };
    } catch (error) {
      return fail(502, { error: error instanceof Error ? error.message : String(error) });
    }
  },
  unsnooze: async ({ request }) => {
    const fields = await request.formData();
    const emailId = Number(fields.get('id'));
    const succeededIds = undoIds(fields);
    if (!Number.isInteger(emailId) || emailId <= 0 || !succeededIds)
      return fail(400, { error: 'Undo requires the messages changed by the snooze.' });
    const database = getDatabase();
    const account = messageAccount(database, emailId);
    if (!account) return fail(404, { error: 'The thread is no longer available.' });
    try {
      const result = await cancelSnooze(database, account, emailId, succeededIds);
      if (result.error) return fail(502, { error: result.error });
      return { message: 'Message moved back to the inbox.' };
    } catch (error) {
      return fail(502, { error: error instanceof Error ? error.message : String(error) });
    }
  },
  saveRemoteImageRule: async ({ request }) => {
    const fields = await request.formData();
    const id = Number(fields.get('id'));
    const kind = fields.get('kind');
    if (!Number.isInteger(id) || id <= 0 || (kind !== 'address' && kind !== 'domain')) {
      return fail(400, { error: 'The image setting is invalid.' });
    }
    const database = getDatabase();
    const email = getEmail(database, id);
    if (!email) return fail(404, { error: 'The message is no longer available.' });
    const value =
      kind === 'address' ? senderAddress(email.fromAddress) : senderDomain(email.fromAddress);
    if (!value) return fail(400, { error: 'This message has no valid sender address.' });
    saveRemoteImageRule(database, { kind, value });
    return { message: `Remote images will load from ${value}.` };
  },
  saveImportanceRule: async ({ request }) => {
    const fields = await request.formData();
    const id = Number(fields.get('id'));
    if (!Number.isInteger(id) || id <= 0) return fail(400, { error: 'The message is invalid.' });
    const database = getDatabase();
    const email = getEmail(database, id);
    if (!email) return fail(404, { error: 'The message is no longer available.' });
    try {
      const rule = normalizeImportanceRule(
        fields.get('kind'),
        fields.get('pattern'),
        fields.get('importance')
      );
      saveImportanceRule(database, email.accountEmail, rule);
      return { message: 'Importance rule saved. It applies to new messages.' };
    } catch (error) {
      return fail(400, {
        error: error instanceof Error ? error.message : 'Could not save the importance rule.',
      });
    }
  },
};
