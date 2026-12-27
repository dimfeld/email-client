import { outboxWorker } from '$lib/server/outbox';
import { historicalBackfillWorker } from '$lib/server/historical-backfill';
import { snoozeWorker } from '$lib/server/snooze';
import { reminderWorker } from '$lib/server/reminders';
import { attachmentWorker } from '$lib/server/attachments';
import { startGmailSubscribers } from '$lib/server/gmail-subscriber';
import { startGmailBackfill } from '$lib/server/gmail-backfill';
import { startGmailHistoryPoll } from '$lib/server/gmail-history-poll';
import { startGmailWatchRenewal } from '$lib/server/gmail-watch-renewal';
import { startGoogleDataSync } from '$lib/server/google-auto-sync';
import { appleBadgeWorker } from '$lib/server/apple-push';

const subscriberKey = Symbol.for('email-check.gmail-subscribers');
const backfillKey = Symbol.for('email-check.gmail-backfill');
const historyPollKey = Symbol.for('email-check.gmail-history-poll');
const watchRenewalKey = Symbol.for('email-check.gmail-watch-renewal');
const googleDataSyncKey = Symbol.for('email-check.google-data-sync');
const globalSubscribers = globalThis as typeof globalThis & Record<symbol, unknown>;

globalSubscribers[subscriberKey] ??= startGmailSubscribers();
globalSubscribers[backfillKey] ??= startGmailBackfill();
globalSubscribers[historyPollKey] ??= startGmailHistoryPoll();
globalSubscribers[watchRenewalKey] ??= startGmailWatchRenewal();
globalSubscribers[googleDataSyncKey] ??= startGoogleDataSync();

historicalBackfillWorker();

outboxWorker();
snoozeWorker();
reminderWorker();
attachmentWorker();
appleBadgeWorker();
