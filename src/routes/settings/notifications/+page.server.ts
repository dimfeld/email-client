import { fail } from '@sveltejs/kit';
import { sendAppleTest } from '$lib/server/apple-push';
import { getDatabase } from '$lib/server/db';
import { getVapidPublicKey } from '$lib/server/push';
import type { Actions, PageServerLoad } from './$types';

export const load: PageServerLoad = ({ setHeaders }) => {
  setHeaders({ 'cache-control': 'no-store' });
  return { vapidPublicKey: getVapidPublicKey() };
};

export const actions: Actions = {
  async testApplePush() {
    try {
      const result = await sendAppleTest(getDatabase());
      if (!result.configured) {
        return fail(503, { testError: 'Set the APNs environment variables on the server first.' });
      }
      if (!result.statuses.length) {
        return fail(409, { testError: 'Turn on New Mail Notifications in the iPhone app first.' });
      }
      const accepted = result.statuses.filter((status) => status === 200).length;
      const detail = [...new Set(result.statuses.filter((status) => status !== 200))]
        .map((status) => (status ? `HTTP ${status}` : 'connection failed'))
        .join(', ');
      const message = `Apple accepted the test notification for ${accepted} of ${result.statuses.length} devices.`;
      return accepted === result.statuses.length
        ? { testMessage: message }
        : fail(502, { testError: `${message} Failed requests returned ${detail}.` });
    } catch (error) {
      console.error('Cannot send the Apple push test.', error);
      return fail(500, {
        testError: 'Could not send the test. Check the APNs key and server logs.',
      });
    }
  },
};
