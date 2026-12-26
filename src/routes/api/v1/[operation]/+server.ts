import { handleNativeRequest } from '$lib/server/native/api';
import type { RequestHandler } from './$types';

export const POST: RequestHandler = ({ request, params }) =>
  handleNativeRequest(request, params.operation);
