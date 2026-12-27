import { json } from '@sveltejs/kit';
import { getDatabase } from '$lib/server/db';
import { chatResponse } from '$lib/server/chat-response';
import type { RequestHandler } from './$types';

export const POST: RequestHandler = async ({ request, url }) => {
  if (request.headers.get('origin') !== url.origin)
    return json({ error: 'The request origin is invalid.' }, { status: 403 });
  const data: unknown = await request.json().catch(() => null);
  return chatResponse(getDatabase(), data, request.signal);
};
