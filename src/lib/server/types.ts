import type { Importance } from '$lib/categories';
export type { Category, CategoryLevel } from '$lib/categories';

export type EmailCategory = string;

/** One MIME part of a Gmail message that has a file. */
export type IncomingAttachment = {
  /** The Gmail part ID, for example `1.2`. It is the same for each download of the message. */
  partId: string;
  filename: string;
  mimeType: string;
  size: number;
  /** Gmail gives the ID for `messages.attachments.get`. Small parts have `data` instead. */
  gmailAttachmentId?: string;
  /** base64url content of a small part. */
  data?: string;
  /** The Content-ID header without angle brackets. HTML refers to it as `cid:`. */
  contentId?: string;
  inline: boolean;
};

export type IncomingEmail = {
  id: string;
  threadId?: string;
  from?: string;
  to?: string;
  subject?: string;
  date?: string;
  snippet?: string;
  bodyText?: string;
  bodyHtml?: string;
  bodyTruncated?: boolean;
  labels?: string[];
  headers?: Record<string, string>;
  /** Undefined means that the source did not give the MIME parts. Stored attachments do not change. */
  attachments?: IncomingAttachment[];
};

export type GmailWatchPayload = {
  source: 'gmail';
  account: string;
  historyId?: string;
  deletedMessageIds: string[];
  messages: IncomingEmail[];
};

export type Classification = {
  category: EmailCategory;
  importance: Importance | null;
  hasActionItem: boolean;
  actionItemProbability: number;
  hasReminder: boolean;
  reminderProbability: number;
  model: string;
  categoryConfidence: number;
  importanceConfidence: number | null;
  categoryProbabilities: Record<string, number>;
  importanceProbabilities: Record<string, number>;
};

export type ExtractedActionItem = {
  title: string;
  details: string | null;
  dueAt: string | null;
};

export type ExtractedReminder = {
  title: string;
  details: string | null;
  remindAt: string | null;
};

export type EmailExtraction = {
  actionItems: ExtractedActionItem[];
  reminders: ExtractedReminder[];
  model: string;
};

export type StoredEmail = {
  id: number;
  accountEmail: string;
  gmailId: string;
  threadId: string | null;
  threadKey: string;
  fromAddress: string;
  toAddresses: string;
  subject: string;
  messageDate: string | null;
  sortTime: number;
  snippet: string;
  bodyText: string;
  bodyHtml: string | null;
  bodyTruncated: boolean;
  labels: string[];
  headers?: Record<string, string>;
  category: EmailCategory | null;
  importance: Importance | null;
  hasActionItem: boolean | null;
  actionItemProbability: number | null;
  hasReminder: boolean | null;
  reminderProbability: number | null;
  actionItems: ExtractedActionItem[];
  reminders: ExtractedReminder[];
  extractionModel: string | null;
  extractionError: string | null;
  categoryConfidence: number | null;
  importanceConfidence: number | null;
  classificationError: string | null;
  deletedAt: string | null;
  attachments?: EmailAttachment[];
};

export type EmailAttachment = {
  id: number;
  filename: string;
  mimeType: string;
  size: number;
  contentId: string | null;
  inline: boolean;
  /**
   * stored: the file is on the server. pending: the worker will download it.
   * remote: only in Gmail; it downloads when a person opens it. removed: a person deleted the local copy.
   */
  status: 'pending' | 'stored' | 'remote' | 'removed' | 'failed';
  error: string | null;
};

export type EmailSummary = Pick<
  StoredEmail,
  | 'id'
  | 'accountEmail'
  | 'fromAddress'
  | 'subject'
  | 'messageDate'
  | 'snippet'
  | 'labels'
  | 'category'
  | 'importance'
> & {
  threadKey?: string;
  latestMessageId?: number;
  latestSortTime?: number;
  unread?: boolean;
  starred?: boolean;
  snoozedUntil?: number;
};

export type SyncedContact = {
  accountEmail: string;
  resourceName: string;
  displayName: string;
  emails: string[];
  phones: string[];
  organization: string | null;
  photoUrl?: string | null;
};

export type SyncedCalendar = {
  accountEmail: string;
  calendarId: string;
  summary: string;
  timeZone: string | null;
  backgroundColor: string | null;
  selected: boolean;
};

export type SyncedCalendarEvent = {
  accountEmail: string;
  calendarId: string;
  eventId: string;
  summary: string;
  description: string | null;
  location: string | null;
  startAt: string;
  endAt: string;
  allDay: boolean;
  status: string;
  htmlLink: string | null;
  meetingLink?: string | null;
  organizer: string | null;
  attendees: string[];
  responseStatus?: string | null;
};
