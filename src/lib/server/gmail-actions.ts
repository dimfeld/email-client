import type { DatabaseSync } from 'node:sqlite';
import { setTimeout as delay } from 'node:timers/promises';
import {
  changeEmailLabels,
  getThreadActionTargets,
  listAccounts,
  markDeleted,
  markUndeleted,
} from './db';
import { queueGmailAccountWork } from './gmail-account-queue';
import {
  GoogleApiError,
  googleApiRequest,
  isGoogleRateLimitError,
  type GoogleAccount,
} from './google-api';

const MAX_RATE_LIMIT_RETRIES = 3;
const MAX_RATE_LIMIT_WAIT_MS = 30_000;

/** `unarchive` and `undelete` reverse `archive` and `delete`, for Undo. */
export type GmailMessageAction =
  | 'archive'
  | 'delete'
  | 'unarchive'
  | 'undelete'
  | 'markRead'
  | 'markUnread'
  | 'star'
  | 'unstar'
  | 'markImportant'
  | 'unmarkImportant';

export const labelChanges = {
  archive: { removeLabelIds: ['INBOX'] },
  unarchive: { addLabelIds: ['INBOX'] },
  markRead: { removeLabelIds: ['UNREAD'] },
  markUnread: { addLabelIds: ['UNREAD'] },
  star: { addLabelIds: ['STARRED'] },
  unstar: { removeLabelIds: ['STARRED'] },
  markImportant: { addLabelIds: ['IMPORTANT'] },
  unmarkImportant: { removeLabelIds: ['IMPORTANT'] },
};

export async function runGmailMessageAction(
  account: GoogleAccount,
  gmailId: string,
  action: GmailMessageAction,
  request: typeof googleApiRequest = googleApiRequest
): Promise<void> {
  const messageUrl = `https://gmail.googleapis.com/gmail/v1/users/me/messages/${encodeURIComponent(gmailId)}`;
  const endpoint = action === 'delete' ? 'trash' : action === 'undelete' ? 'untrash' : 'modify';
  const data = action === 'delete' || action === 'undelete' ? undefined : labelChanges[action];
  for (let retry = 0; ; retry++) {
    try {
      await request(account, `${messageUrl}/${endpoint}`, { method: 'POST', data });
      return;
    } catch (error) {
      if (retry >= MAX_RATE_LIMIT_RETRIES || !isGoogleRateLimitError(error)) throw error;
      const retryAfterMs = error instanceof GoogleApiError ? (error.retryAfterMs ?? 0) : 0;
      const waitMs = Math.max(1000 * 2 ** retry + Math.random() * 250, retryAfterMs);
      if (waitMs > MAX_RATE_LIMIT_WAIT_MS) throw error;
      await delay(waitMs);
    }
  }
}

/** Applies one change within an account queue entry. */
export async function applyGmailMessageAction(
  database: DatabaseSync,
  account: GoogleAccount,
  gmailId: string,
  action: GmailMessageAction,
  request: typeof googleApiRequest = googleApiRequest
): Promise<void> {
  await runGmailMessageAction(account, gmailId, action, request);
  if (action === 'delete') markDeleted(database, account.email, [gmailId]);
  else if (action === 'undelete') markUndeleted(database, account.email, [gmailId]);
  else changeEmailLabels(database, account.email, [gmailId], labelChanges[action]);
}

export async function applyGmailThreadAction(
  database: DatabaseSync,
  account: GoogleAccount,
  localMessageId: number,
  action: GmailMessageAction,
  succeededIds?: number[],
  request: typeof googleApiRequest = googleApiRequest
): Promise<{ succeededIds: number[]; total: number; error: string | null }> {
  return queueGmailAccountWork(account.email, async () => {
    const targets = getThreadActionTargets(database, localMessageId, action, succeededIds);
    const completed: number[] = [];
    for (const target of targets) {
      if (target.accountEmail !== account.email) continue;
      try {
        await applyGmailMessageAction(database, account, target.gmailId, action, request);
        completed.push(target.id);
      } catch (error) {
        return {
          succeededIds: completed,
          total: targets.length,
          error: error instanceof Error ? error.message : String(error),
        };
      }
    }
    return { succeededIds: completed, total: targets.length, error: null };
  });
}

/** A thread for a bulk action. `succeededIds` limits an Undo to the messages that changed. */
export type BulkThreadItem = { id: number; succeededIds?: number[] };
export type BulkThreadResult = { id: number; succeededIds: number[]; error: string | null };

// Applies `action` to each thread in its own account. A failed thread does not stop the others.
export async function applyGmailBulkThreadAction(
  database: DatabaseSync,
  items: BulkThreadItem[],
  action: GmailMessageAction,
  request: typeof googleApiRequest = googleApiRequest
): Promise<BulkThreadResult[]> {
  const accounts = listAccounts(database);
  return Promise.all(
    items.map(async ({ id, succeededIds }) => {
      const targets = getThreadActionTargets(database, id, action, succeededIds);
      const account = accounts.find((item) => item.email === targets[0]?.accountEmail);
      if (!account) return { id, succeededIds: [], error: 'The thread is no longer available.' };
      const result = await applyGmailThreadAction(
        database,
        account,
        id,
        action,
        succeededIds,
        request
      );
      return { id, succeededIds: result.succeededIds, error: result.error };
    })
  );
}
