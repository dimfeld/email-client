import { fail } from '@sveltejs/kit';
import {
  attachmentStorageRoot,
  getAttachmentStorageStats,
  largestAttachmentIdsOver,
  listManagedAttachments,
  removeStoredAttachments,
  restoreAttachments,
  storedAttachmentIdsBefore,
  type AttachmentFilter,
} from '$lib/server/attachment-store';
import { attachmentWorker } from '$lib/server/attachments';
import { getDatabase, listAccounts } from '$lib/server/db';
import { publishStateChange } from '$lib/server/state-events';
import { formatBytes } from '$lib/attachments';
import type { Actions, PageServerLoad } from './$types';

const PAGE_SIZE = 100;
const statuses = ['stored', 'pending', 'remote', 'removed', 'failed', 'all'] as const;

function readFilter(url: URL) {
  const status = url.searchParams.get('status');
  const sort = url.searchParams.get('sort') === 'date' ? 'date' : 'size';
  const direction = url.searchParams.get('direction');
  const page = Math.max(1, Math.floor(Number(url.searchParams.get('page')) || 1));
  return {
    status: (statuses as readonly string[]).includes(status ?? '')
      ? (status as NonNullable<AttachmentFilter['status']>)
      : 'stored',
    sort,
    // The default lists the largest or the oldest first.
    direction:
      direction === 'asc' || direction === 'desc' ? direction : sort === 'date' ? 'asc' : 'desc',
    account: url.searchParams.get('account') || null,
    page,
  } as const;
}

export const load: PageServerLoad = ({ url, depends, setHeaders }) => {
  depends('app:attachments');
  depends('app:mail');
  setHeaders({ 'cache-control': 'no-store' });
  const database = getDatabase();
  const filter = readFilter(url);
  const { attachments, total } = listManagedAttachments(database, {
    status: filter.status,
    sort: filter.sort,
    direction: filter.direction,
    account: filter.account ?? undefined,
    limit: PAGE_SIZE,
    offset: (filter.page - 1) * PAGE_SIZE,
  });
  // The bulk forms first show what they would remove.
  const account = filter.account ?? undefined;
  const before = url.searchParams.get('before');
  const beforeTime = before ? Date.parse(before) : Number.NaN;
  const target = url.searchParams.get('targetMegabytes');
  const targetBytes = target === null || target === '' ? Number.NaN : Number(target) * 1024 * 1024;
  const preview = {
    before: Number.isFinite(beforeTime)
      ? {
          value: before!,
          ...summarize(storedAttachmentIdsBefore(database, beforeTime, account)),
        }
      : null,
    largest:
      Number.isFinite(targetBytes) && targetBytes >= 0
        ? {
            value: target!,
            ...summarize(largestAttachmentIdsOver(database, Math.floor(targetBytes), account)),
          }
        : null,
  };
  return {
    filter,
    preview,
    attachments,
    total,
    pageSize: PAGE_SIZE,
    stats: getAttachmentStorageStats(database, filter.account ?? undefined),
    accounts: listAccounts(database).map(({ email, alias }) => ({ email, alias })),
    storageRoot: attachmentStorageRoot(),
  };
};

function summarize(result: { ids: number[]; bytes: number }) {
  return { count: result.ids.length, bytes: result.bytes };
}

function readIds(fields: FormData): number[] {
  return fields
    .getAll('id')
    .map(Number)
    .filter((id) => Number.isSafeInteger(id) && id > 0);
}

function readAccount(fields: FormData): string | undefined {
  const account = fields.get('account');
  return typeof account === 'string' && account ? account : undefined;
}

function removed(result: { count: number; bytes: number }) {
  publishStateChange('attachments');
  return {
    message:
      result.count === 0
        ? 'No attachments matched.'
        : `Removed ${result.count} ${result.count === 1 ? 'attachment' : 'attachments'} (${formatBytes(result.bytes)}). The messages stay. You can still open the attachments from Gmail.`,
  };
}

export const actions: Actions = {
  remove: async ({ request }) => {
    const ids = readIds(await request.formData());
    if (ids.length === 0) return fail(400, { error: 'Select one or more attachments.' });
    return removed(removeStoredAttachments(getDatabase(), ids));
  },
  restore: async ({ request }) => {
    const ids = readIds(await request.formData());
    if (ids.length === 0) return fail(400, { error: 'Select one or more attachments.' });
    const count = restoreAttachments(getDatabase(), ids);
    publishStateChange('attachments');
    attachmentWorker().wake();
    return {
      message: `${count} ${count === 1 ? 'attachment' : 'attachments'} will download.`,
    };
  },
  removeOlder: async ({ request }) => {
    const fields = await request.formData();
    const before = Date.parse(String(fields.get('before') ?? ''));
    if (!Number.isFinite(before)) return fail(400, { error: 'Enter a date.' });
    const database = getDatabase();
    const { ids } = storedAttachmentIdsBefore(database, before, readAccount(fields));
    return removed(removeStoredAttachments(database, ids));
  },
  removeLargest: async ({ request }) => {
    const fields = await request.formData();
    const megabytes = Number(fields.get('targetMegabytes'));
    if (!Number.isFinite(megabytes) || megabytes < 0)
      return fail(400, { error: 'Enter a storage size of 0 MB or more.' });
    const database = getDatabase();
    const { ids } = largestAttachmentIdsOver(
      database,
      Math.floor(megabytes * 1024 * 1024),
      readAccount(fields)
    );
    return removed(removeStoredAttachments(database, ids));
  },
};
