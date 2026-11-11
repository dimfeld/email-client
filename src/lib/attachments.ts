import type { EmailAttachment } from './server/types';

/** Types that a browser can show without running scripts from the file. */
export function canShowAttachmentInline(mimeType: string): boolean {
  const type = mimeType.toLowerCase();
  return (
    (type.startsWith('image/') && type !== 'image/svg+xml') ||
    type.startsWith('audio/') ||
    type.startsWith('video/') ||
    type === 'application/pdf' ||
    type === 'text/plain'
  );
}

export function attachmentContentDisposition(filename: string, inline: boolean): string {
  const fallback = filename.replace(/[^\x20-\x7e]|["\\]/g, '_') || 'attachment';
  const encoded = encodeURIComponent(filename).replace(
    /['()*]/g,
    (character) => `%${character.charCodeAt(0).toString(16).toUpperCase()}`
  );
  return `${inline ? 'inline' : 'attachment'}; filename="${fallback}"; filename*=UTF-8''${encoded}`;
}

export function attachmentUrl(id: number, download = false): string {
  return `/attachments/${id}${download ? '?download' : ''}`;
}

export function formatBytes(bytes: number): string {
  if (bytes < 1024) return `${bytes} B`;
  const units = ['KB', 'MB', 'GB', 'TB'];
  let value = bytes / 1024;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit += 1;
  }
  return `${value < 10 ? value.toFixed(1) : Math.round(value)} ${units[unit]}`;
}

/**
 * The attachments to list below a message. Inline images that the HTML shows by Content-ID
 * are already visible in the message.
 */
export function listedAttachments(
  attachments: EmailAttachment[] | undefined,
  bodyHtml: string | null
): EmailAttachment[] {
  if (!attachments) return [];
  return attachments.filter(
    (attachment) => !(attachment.contentId && bodyHtml?.includes(`cid:${attachment.contentId}`))
  );
}

/** Content-ID values mapped to attachment URLs, for `cid:` references in the HTML. */
export function inlineImageUrls(
  attachments: EmailAttachment[] | undefined,
  origin: string
): Record<string, string> {
  const result: Record<string, string> = {};
  for (const attachment of attachments ?? [])
    if (attachment.contentId)
      result[attachment.contentId] = `${origin}${attachmentUrl(attachment.id)}`;
  return result;
}
