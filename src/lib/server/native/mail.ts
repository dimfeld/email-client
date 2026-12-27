import { createHash } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';
import sanitizeHtml from 'sanitize-html';
import { addDays } from '$lib/calendar';
import type { Todo } from '$lib/pim';
import { splitQuotedReply } from '$lib/quoted-reply';
import {
  countUnreadUsefulInbox,
  getThreadEmails,
  listAccounts,
  listCalendarEventsBetween,
  listCalendars,
  listCategories,
  listContacts,
  listPendingCalendarInvites,
} from '../db';
import { DraftError, replyRecipients } from '../composer';
import { emailBodyText } from '../email-search';
import { listMail, type MailListQuery } from '../mail-list';
import { listNotes } from '../notes';
import { listPimCategories } from '../pim-categories';
import { listTodos } from '../todos';
import type { StoredEmail } from '../types';
import { nativeState } from './schema';

export type ThreadID = { account: string; key: string };

// Hold a read transaction only while reading local rows. A version and its body
// must come from the same snapshot, even if an import is running.
export function snapshot<T>(db: DatabaseSync, read: () => T): T {
  db.exec('BEGIN');
  try {
    const result = read();
    db.exec('COMMIT');
    return result;
  } catch (error) {
    db.exec('ROLLBACK');
    throw error;
  }
}

function threadLookup(db: DatabaseSync, accounts: { email: string }[]) {
  // Reply All excludes the user's own addresses. Update cached recipients when
  // the set of addresses changes, even if the original messages did not change.
  const addressVersion = createHash('sha256')
    .update(JSON.stringify(accounts.map(({ email }) => email.toLowerCase()).sort()))
    .digest('base64url')
    .slice(0, 16);
  const statement =
    db.prepare(`SELECT t.latest_email_id, t.native_revision, s.wake_at, s.email_ids_json
    FROM threads t LEFT JOIN snoozes s ON s.account_email = t.account_email
      AND s.thread_key = t.thread_key
    WHERE t.account_email = ? AND t.thread_key = ?`);
  return (id: ThreadID) => {
    const row = statement.get(id.account, id.key);
    if (!row) return null;
    const wakeAt = row.wake_at == null ? null : Number(row.wake_at);
    return {
      id,
      wakeAt,
      latest: Number(row.latest_email_id),
      snoozed: row.email_ids_json,
      version: 'mail2/' + addressVersion + '/' + row.native_revision + '/' + (wakeAt ?? ''),
    };
  };
}

/** One window per account and mailbox. An active account must not displace a quiet one. */
export function mailManifest(db: DatabaseSync, limit: number, extra: ThreadID[]) {
  const accounts = listAccounts(db).map(
    ({ email, displayName, alias, enabled, refreshToken, contactsSyncedAt }) => ({
      email,
      displayName,
      alias,
      contactsSyncedAt,
      connected: Boolean(enabled && refreshToken),
      hasOlder: false,
    })
  );
  const byLabel = db.prepare(`SELECT thread_key FROM thread_labels
    WHERE account_email = ? AND label = ?
    ORDER BY latest_sort_time DESC, latest_email_id DESC LIMIT ?`);
  const recent = db.prepare(`SELECT thread_key FROM threads WHERE account_email = ?
    ORDER BY latest_sort_time DESC, latest_email_id DESC LIMIT ?`);
  const snoozed = db.prepare(`SELECT thread_key FROM snoozes WHERE account_email = ?
    ORDER BY wake_at LIMIT ?`);
  const lookup = threadLookup(db, accounts);
  const threads: { id: ThreadID; version: string }[] = [];
  const seen = new Set<string>();
  function add(id: ThreadID) {
    const key = JSON.stringify([id.account, id.key]);
    if (seen.has(key)) return;
    seen.add(key);
    const row = lookup(id);
    if (row) threads.push({ id, version: row.version });
  }
  for (const account of accounts) {
    const { email } = account;
    const latest = recent.all(email, limit + 1);
    account.hasOlder = latest.length > limit;
    for (const row of [
      ...byLabel.all(email, 'INBOX', limit),
      ...byLabel.all(email, 'STARRED', limit),
      ...snoozed.all(email, limit),
      ...byLabel.all(email, 'SENT', limit),
      ...latest.slice(0, limit),
    ])
      add({ account: email, key: String(row.thread_key) });
  }
  for (const id of extra) add(id);
  const { serverId, libraryVersion } = nativeState(db);
  return {
    serverId,
    libraryVersion,
    accounts,
    categories: listCategories(db),
    threads,
    unreadUsefulCount: countUnreadUsefulInbox(db),
  };
}

export function mailPage(db: DatabaseSync, input: MailListQuery) {
  const page = listMail(db, input);
  const lookup = threadLookup(db, listAccounts(db));
  return {
    threads: page.emails.map((mail) => {
      const id = { account: mail.accountEmail, key: mail.threadKey! };
      return { id, version: lookup(id)!.version };
    }),
    hasMore: page.hasMore,
  };
}

// Keep a readable plain-text version for messages that contain only HTML.
function readableBody(email: StoredEmail) {
  if (email.bodyText.trim()) return email.bodyText;
  const html = sanitizeHtml(email.bodyHtml ?? '', {
    allowedTags: ['a', 'br', 'p', 'div', 'li', 'tr', 'h1', 'h2', 'h3', 'h4', 'hr'],
    allowedAttributes: { a: ['href'] },
    allowedSchemes: ['https', 'http', 'mailto'],
    allowProtocolRelative: false,
  });
  return emailBodyText(
    '',
    html
      .replace(/<a href="((?:https?:\/\/|mailto:)[^"]*)">([\s\S]*?)<\/a>/gi, '$2 ($1)')
      .replace(/<br\s*\/?>|<hr\s*\/?>|<\/(?:p|div|li|tr|h[1-4])>/gi, '\n')
  )
    .replace(/[ \t]+\n/g, '\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

function nativeMessage(email: StoredEmail, accounts: { email: string }[]) {
  let reply = { to: '', cc: '' };
  try {
    reply = replyRecipients(email, accounts, true);
  } catch (error) {
    // A malformed address must not prevent the rest of the mailbox from syncing.
    if (!(error instanceof DraftError)) throw error;
  }
  const { latest, quotedContext } = splitQuotedReply(readableBody(email));
  return {
    id: email.gmailId,
    from: email.fromAddress,
    to: email.toAddresses,
    cc: email.headers?.cc ?? '',
    replyTo: reply.to,
    replyCc: reply.cc,
    subject: email.subject,
    sentAt: email.sortTime,
    snippet: email.snippet,
    body: latest || quotedContext,
    bodyHtml: email.bodyHtml,
    quote: latest ? quotedContext : '',
    truncated: email.bodyTruncated,
    labels: email.labels.filter((label) =>
      ['INBOX', 'STARRED', 'UNREAD', 'SENT', 'IMPORTANT', 'DRAFT'].includes(label)
    ),
    category: email.category,
    importance: email.importance,
    categoryConfidence: email.categoryConfidence,
    importanceConfidence: email.importanceConfidence,
    hasActionItem: email.hasActionItem,
    actionItemProbability: email.actionItemProbability,
    hasReminder: email.hasReminder,
    reminderProbability: email.reminderProbability,
    classificationFailed: Boolean(email.classificationError),
    actionItems: email.actionItems,
    reminders: email.reminders,
    attachments: (email.attachments ?? []).map(({ id, filename, size, mimeType, contentId }) => ({
      id,
      filename,
      size,
      mimeType,
      contentId,
    })),
  };
}

export function readThreads(db: DatabaseSync, ids: ThreadID[]) {
  const accounts = listAccounts(db);
  const lookup = threadLookup(db, accounts);
  return ids.flatMap((id) => {
    const row = lookup(id);
    if (!row) return [];
    const emails = getThreadEmails(db, row.latest, id.account);
    const snoozed = new Set<number>(row.snoozed ? JSON.parse(String(row.snoozed)) : []);
    return [
      {
        id,
        version: row.version,
        wakeAt: row.wakeAt,
        snoozedMessages: emails
          .filter((email) => snoozed.has(email.id))
          .map((email) => email.gmailId),
        messages: emails.map((email) => nativeMessage(email, accounts)),
      },
    ];
  });
}

// Include the account and Gmail IDs so the client can open a saved message offline.
export function nativeTodos(db: DatabaseSync, todos: Todo[] = listTodos(db)) {
  const source = db.prepare(`SELECT account_email AS account, thread_key AS key, gmail_id AS message
    FROM emails WHERE id = ? AND deleted_at IS NULL`);
  return todos.map((todo) => ({
    ...todo,
    source: todo.sourceEmailId ? (source.get(todo.sourceEmailId) ?? null) : null,
  }));
}

export function readEvents(db: DatabaseSync, start: string, end: string) {
  // The original event offset can be 25 hours from the device (UTC−11 to UTC+14).
  // Include a second boundary day. The device clips events to its local dates.
  return listCalendarEventsBetween(db, addDays(start, -1), addDays(end, 1)).filter(
    (event) => event.status !== 'cancelled'
  );
}

export function readLibrary(db: DatabaseSync) {
  const { day, libraryVersion } = nativeState(db);
  const start = addDays(day, -14);
  const end = addDays(day, 61);
  return {
    version: libraryVersion,
    start,
    end,
    contacts: listContacts(db).map(
      ({ accountEmail, resourceName, displayName, emails, phones, organization }) => ({
        accountEmail,
        resourceName,
        displayName,
        emails,
        phones,
        organization,
      })
    ),
    calendars: listCalendars(db),
    events: readEvents(db, start, end),
    invitations: listPendingCalendarInvites(db),
    categories: listPimCategories(db),
    notes: listNotes(db),
    todos: nativeTodos(db),
  };
}
