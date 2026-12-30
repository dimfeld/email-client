import { applePushInput, setApplePushDevice } from '../apple-push';
import { createHash, timingSafeEqual } from 'node:crypto';
import type { DatabaseSync } from 'node:sqlite';
import { z } from 'zod';
import { getAttachmentRecord } from '../attachment-store';
import { AttachmentUnavailableError, readAttachmentContent } from '../attachments';
import { senderAvatar } from '../avatars';
import { CalendarResponseError } from '../calendar-response';
import { chatResponse } from '../chat-response';
import type { ChatDependencies } from '../email-chat';
import { DraftError } from '../composer';
import { getDatabase, getEmailActionTarget } from '../db';
import { listSearchDomains, SearchQueryError } from '../email-search';
import { GoogleApiError, type googleApiRequest } from '../google-api';
import { NoteConflictError } from '../notes';
import { outboxWorker } from '../outbox';
import { PimValidationError } from '../pim-categories';
import { snoozeWorker } from '../snooze';
import { createStateEvents } from '../state-events';
import {
  changeInput,
  changeMail,
  ClientError,
  deliveryStatus,
  operationId,
  submitInput,
  submitMail,
  threadId,
  undoSubmission,
} from './actions';
import { draftsInput, nativeDrafts } from './drafts';
import { importanceInput, importanceRules } from './importance';
import { mailManifest, mailPage, readEvents, readLibrary, readThreads, snapshot } from './mail';
import {
  changeInvitation,
  changeOrganizer,
  eventsInput,
  invitationInput,
  organizerInput,
} from './organizer';
import { installNativeSync, nativeState } from './schema';

const headers = { 'cache-control': 'private, no-store', 'x-content-type-options': 'nosniff' };
const json = (data: unknown, status = 200) => Response.json(data, { status, headers });
const failure = (status: number, error: string) => json({ error }, status);

const manifestInput = z.object({
  limit: z.number().int().min(1).max(1000).default(100),
  extra: z.array(threadId).max(500).default([]),
});
const accountInput = z.object({
  account: z.string().min(1).max(1024).optional(),
});
const pageInput = accountInput.extend({
  view: z.enum(['inbox', 'sent', 'starred', 'snoozed', 'all']),
  filter: z.string().max(1024).default('all'),
  search: z.string().max(1024).trim().default(''),
  limit: z.number().int().positive().max(100).default(50),
  offset: z.number().int().nonnegative().default(0),
});
const threadsInput = z.object({ ids: z.array(threadId).min(1).max(25) });
const attachmentInput = z.object({
  id: z.number().int().positive(),
  account: z.string(),
  message: z.string(),
});
const avatarInput = z.object({
  account: z
    .email()
    .max(320)
    .transform((address) => address.toLowerCase()),
  address: z
    .email()
    .max(320)
    .transform((address) => address.toLowerCase()),
});

type Dependencies = {
  chat?: ChatDependencies;
  database?: DatabaseSync;
  token?: string;
  google?: typeof googleApiRequest;
  wakeOutbox?: () => void;
};

function digest(value: string) {
  return createHash('sha256').update(value).digest();
}

/** All operations, including reads, use JSON POST so a query or address stays out of access logs. */
export async function handleNativeRequest(
  request: Request,
  operation: string,
  deps: Dependencies = {}
) {
  const token = (deps.token ?? process.env.EMAIL_CHECK_CLIENT_TOKEN ?? '').trim();
  if (!token) return failure(404, 'The native client API is disabled.');
  if (
    !timingSafeEqual(digest(request.headers.get('authorization') ?? ''), digest('Bearer ' + token))
  )
    return failure(401, 'Check the server token.');
  if (
    request.headers.get('content-type')?.split(';')[0].trim().toLowerCase() !== 'application/json'
  )
    return failure(415, 'Send a JSON request.');
  let data: unknown;
  try {
    data = await request.json();
  } catch {
    return failure(400, 'The request is not valid JSON.');
  }
  try {
    const db = deps.database ?? getDatabase();
    installNativeSync(db);
    const serverId = request.headers.get('x-email-check-server');
    if ((serverId || operation !== 'manifest') && serverId !== nativeState(db).serverId)
      return failure(
        412,
        'The server database has changed. Disconnect and check the server address.'
      );
    switch (operation) {
      case 'chat':
        return chatResponse(db, data, request.signal, {
          ...deps.chat,
          google: deps.google,
          nativeReferences: true,
        });
      case 'changes':
        return createStateEvents(request.signal);
      case 'apple-push':
        return setApplePushDevice(db, applePushInput.parse(data))
          ? json({})
          : failure(503, 'Apple push is not configured on this server.');
      case 'manifest': {
        const { limit, extra } = manifestInput.parse(data);
        return json(snapshot(db, () => mailManifest(db, limit, extra)));
      }
      case 'list':
        return json(snapshot(db, () => mailPage(db, pageInput.parse(data))));
      case 'importance':
        return json(importanceRules(db, importanceInput.parse(data)));
      case 'domains': {
        // The client already has the contacts. It completes the query on the device.
        const { account } = accountInput.parse(data);
        return json({ domains: listSearchDomains(db, account) });
      }
      case 'threads':
        return json(
          snapshot(db, () => ({ threads: readThreads(db, threadsInput.parse(data).ids) }))
        );
      case 'library':
        return json(snapshot(db, () => readLibrary(db)));
      case 'organizer':
        return json(changeOrganizer(db, organizerInput.parse(data)));
      case 'events': {
        const { start, end } = eventsInput.parse(data);
        return json({ events: readEvents(db, start, end) });
      }
      case 'invitation':
        return json(await changeInvitation(db, invitationInput.parse(data), deps.google));
      case 'avatar': {
        const { account, address } = avatarInput.parse(data);
        const image = await senderAvatar(account, address, db, true);
        if (!image) return failure(404, 'No sender image is available.');
        const contentType = image.headers.get('content-type')!;
        return new Response(image.body, { headers: { ...headers, 'content-type': contentType } });
      }
      case 'attachment': {
        const input = attachmentInput.parse(data);
        const record = getAttachmentRecord(db, input.id);
        if (
          !record ||
          record.accountEmail !== input.account ||
          record.gmailId !== input.message ||
          !getEmailActionTarget(db, record.emailId)
        )
          return failure(404, 'The attachment is no longer available.');
        const content = await readAttachmentContent(db, record, deps.google);
        return new Response(new Uint8Array(content), {
          headers: {
            ...headers,
            'content-type': 'application/octet-stream',
            'content-disposition': 'attachment',
          },
        });
      }
      case 'change': {
        const command = changeInput.parse(data);
        try {
          return json(await changeMail(db, command, deps.google));
        } finally {
          // Only the app database uses the shared worker. Tests and the preview use their own database.
          if (!deps.database && command.action === 'snooze') snoozeWorker().wake();
        }
      }
      case 'drafts': {
        const command = draftsInput.parse(data);
        const result = await nativeDrafts(db, command, deps.google);
        if (command.action === 'queue' && 'status' in result && result.status === 'queued') {
          if (deps.wakeOutbox) deps.wakeOutbox();
          else outboxWorker().wake();
        }
        return json(result);
      }
      case 'submit': {
        const delivery = await submitMail(db, submitInput.parse(data), deps.google);
        if (delivery.status === 'queued') {
          if (deps.wakeOutbox) deps.wakeOutbox();
          else outboxWorker().wake();
        }
        return json(delivery);
      }
      case 'delivery':
        return json(
          deliveryStatus(db, z.object({ ids: z.array(operationId).max(100) }).parse(data).ids)
        );
      case 'undo':
        return json(undoSubmission(db, z.object({ id: operationId }).parse(data).id));
      default:
        return failure(404, 'This operation is not available.');
    }
  } catch (error) {
    if (error instanceof ClientError || error instanceof DraftError) {
      const response = failure(error.status, error.message);
      if (error instanceof ClientError && error.retryAfterSeconds !== undefined)
        response.headers.set('retry-after', String(error.retryAfterSeconds));
      return response;
    }
    if (error instanceof NoteConflictError || error instanceof CalendarResponseError)
      return failure(409, error.message);
    if (error instanceof PimValidationError) return failure(400, error.message);
    if (error instanceof SearchQueryError) return failure(400, error.message);
    if (error instanceof z.ZodError) return failure(400, 'Check the request fields and limits.');
    if (error instanceof AttachmentUnavailableError)
      return failure(410, 'The attachment is unavailable.');
    if (
      error instanceof GoogleApiError &&
      error.status &&
      [400, 401, 403, 404].includes(error.status)
    )
      return failure(
        409,
        'Google rejected this change. Check the message and the account connection.'
      );
    // Provider and database errors may contain private diagnostics.
    return failure(502, 'The server could not complete the request. Try again later.');
  }
}
