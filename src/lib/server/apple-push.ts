import { nativeState } from './native/schema';
import { sign } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { connect } from 'node:http2';
import type { DatabaseSync } from 'node:sqlite';
import { z } from 'zod';
import { senderName } from '$lib/mail-list';
import type { IncomingEmail } from './types';

export const applePushInput = z.object({
  token: z.string().regex(/^(?:[a-f0-9]{2}){16,256}$/),
  enabled: z.boolean(),
});

function settings() {
  const { APNS_TEAM_ID, APNS_KEY_ID, APNS_KEY_FILE, APNS_TOPIC, APNS_ENVIRONMENT } = process.env;
  if (!APNS_TEAM_ID || !APNS_KEY_ID || !APNS_KEY_FILE || !APNS_TOPIC) return;
  if (APNS_ENVIRONMENT !== 'development' && APNS_ENVIRONMENT !== 'production') return;
  return { APNS_TEAM_ID, APNS_KEY_ID, APNS_KEY_FILE, APNS_TOPIC, APNS_ENVIRONMENT };
}

function install(db: DatabaseSync) {
  db.exec('CREATE TABLE IF NOT EXISTS apple_push_devices (token TEXT PRIMARY KEY)');
}

export function setApplePushDevice(db: DatabaseSync, input: z.infer<typeof applePushInput>) {
  install(db);
  if (!input.enabled) {
    db.prepare('DELETE FROM apple_push_devices WHERE token = ?').run(input.token);
  } else {
    if (!settings()) return false;
    db.prepare('INSERT OR IGNORE INTO apple_push_devices VALUES (?)').run(input.token);
  }
  return true;
}

function line(value: string, limit: number) {
  return Array.from(value.replace(/\s+/g, ' ').trim()).slice(0, limit).join('');
}

type Arrival = { email: IncomingEmail; accountEmail: string };

export function appleMailPayload(emails: Arrival[], serverId: string) {
  const { email: latest, accountEmail } = emails.at(-1)!;
  return JSON.stringify({
    serverId,
    account: accountEmail.trim().toLowerCase(),
    key: latest.threadId ? 't:' + latest.threadId : 'm:' + latest.id,
    message: latest.id,
    aps: {
      alert: {
        title: line(senderName(latest.from ?? '') || 'New mail', 100),
        subtitle: line(latest.subject || '(no subject)', 160),
        body: [
          line(latest.snippet || latest.bodyText || '', 240),
          emails.length > 1 ? `+${emails.length - 1} more new messages` : '',
        ]
          .filter(Boolean)
          .join('\n'),
      },
      sound: 'default',
      'thread-id': 'new-mail',
    },
  });
}

let provider: { settings: string; token: string; created: number } | undefined;

export async function sendAppleMail(db: DatabaseSync, emails: Arrival[]) {
  if (!emails.length || !settings()) return;
  await sendApplePush(db, () => appleMailPayload(emails, nativeState(db).serverId));
}

export function sendAppleTest(db: DatabaseSync) {
  return sendApplePush(db, () =>
    JSON.stringify({
      aps: {
        alert: {
          title: 'Email Check',
          subtitle: 'Test notification',
          body: 'Your server can send notifications to this device. This is a sample preview.',
        },
        sound: 'default',
      },
    })
  );
}

async function sendApplePush(db: DatabaseSync, makePayload: () => string) {
  const config = settings();
  if (!config) return { configured: false } as const;
  install(db);
  const devices = db.prepare('SELECT token FROM apple_push_devices').all() as { token: string }[];
  if (!devices.length) return { configured: true, statuses: [] } as const;
  const now = Math.floor(Date.now() / 1000);
  const configuration = JSON.stringify(config);
  if (!provider || provider.settings !== configuration || now - provider.created >= 3000) {
    const encode = (data: object) => Buffer.from(JSON.stringify(data)).toString('base64url');
    const claims =
      encode({ alg: 'ES256', kid: config.APNS_KEY_ID }) +
      '.' +
      encode({ iss: config.APNS_TEAM_ID, iat: now });
    const signature = sign('sha256', Buffer.from(claims), {
      key: readFileSync(config.APNS_KEY_FILE),
      dsaEncoding: 'ieee-p1363',
    });
    provider = {
      settings: configuration,
      token: claims + '.' + signature.toString('base64url'),
      created: now,
    };
  }
  const jwt = provider.token;
  const payload = makePayload();
  const session = connect(
    config.APNS_ENVIRONMENT === 'development'
      ? 'https://api.sandbox.push.apple.com'
      : 'https://api.push.apple.com'
  );
  session.on('error', () => {});
  session.setTimeout(10_000, () => session.destroy(new Error('APNs connection timed out')));
  try {
    const statuses = await Promise.all(
      devices.map(async ({ token }) => {
        try {
          const status = await new Promise<number>((resolve, reject) => {
            const request = session.request({
              ':method': 'POST',
              ':path': '/3/device/' + token,
              authorization: 'bearer ' + jwt,
              'apns-topic': config.APNS_TOPIC,
              'apns-push-type': 'alert',
              'apns-expiration': String(now + 3600),
            });
            request.on('error', reject);
            request.setTimeout(10_000, () => request.destroy(new Error('APNs request timed out')));
            let status = 0;
            request.on('response', (headers) => {
              status = Number(headers[':status']);
            });
            request.on('end', () => resolve(status));
            request.resume();
            request.end(payload);
          });
          if (status === 410) setApplePushDevice(db, { token, enabled: false });
          else if (status !== 200) console.error('Apple push failed with status', status);
          return status;
        } catch {
          console.error('Apple push request failed.');
          return 0;
        }
      })
    );
    return { configured: true, statuses } as const;
  } finally {
    session.close();
  }
}
