import { error } from '@sveltejs/kit';
import { getAttachmentRecord } from '$lib/server/attachment-store';
import { AttachmentUnavailableError, readAttachmentContent } from '$lib/server/attachments';
import { getDatabase } from '$lib/server/db';
import { attachmentContentDisposition, canShowAttachmentInline } from '$lib/attachments';
import type { RequestHandler } from './$types';

export const GET: RequestHandler = async ({ params, url }) => {
  const id = Number(params.id);
  if (!Number.isSafeInteger(id) || id <= 0) error(404, 'The attachment does not exist.');
  const database = getDatabase();
  const record = getAttachmentRecord(database, id);
  if (!record) error(404, 'The attachment does not exist.');
  let content: Buffer;
  try {
    content = await readAttachmentContent(database, record);
  } catch (cause) {
    const message = cause instanceof Error ? cause.message : String(cause);
    error(cause instanceof AttachmentUnavailableError ? 410 : 502, message);
  }
  const inline = !url.searchParams.has('download') && canShowAttachmentInline(record.mimeType);
  return new Response(new Uint8Array(content), {
    headers: {
      'content-type': !inline
        ? 'application/octet-stream'
        : record.mimeType === 'text/plain'
          ? 'text/plain; charset=utf-8'
          : record.mimeType,
      'content-length': String(content.length),
      'content-disposition': attachmentContentDisposition(record.filename, inline),
      'x-content-type-options': 'nosniff',
      // Attachment content comes from other people. It must not run scripts on this origin.
      // A sandboxed document cannot show a PDF in Chrome, so PDFs only get the other limits.
      'content-security-policy':
        record.mimeType === 'application/pdf'
          ? "default-src 'none'; object-src 'none'; script-src 'none'"
          : "sandbox; default-src 'none'; img-src 'self' data:; media-src 'self'; style-src 'unsafe-inline'",
      'cache-control': 'private, max-age=3600',
    },
  });
};
