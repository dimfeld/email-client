// A local preview for the Apple client and its integration test. Everything
// lives in memory. The fake Google transport never sends a message or a reply.
import {
  createDatabase,
  getEmailRowId,
  getThreadEmails,
  replaceCalendars,
  replaceContacts,
  saveClassification,
  saveEmailExtraction,
  upsertAccount,
  upsertEmails,
} from '../src/lib/server/db';
import { handleNativeRequest } from '../src/lib/server/native/api';
import type { ChatDependencies } from '../src/lib/server/email-chat';
import { createNote } from '../src/lib/server/notes';
import { createPimCategory } from '../src/lib/server/pim-categories';
import { createTodo } from '../src/lib/server/todos';
import type { googleApiRequest } from '../src/lib/server/google-api';
import { sendNextDraft } from '../src/lib/server/composer';
import { wakeDueSnoozes } from '../src/lib/server/snooze';

const db = createDatabase(':memory:');
const account = 'alex@example.org';
const second = 'alex@studio.example.org';
const ago = (minutes: number) => new Date(Date.now() - minutes * 60000).toISOString();
upsertAccount(db, { email: account, displayName: 'Personal', refreshToken: 'fixture' });
upsertAccount(db, { email: second, displayName: 'Studio', refreshToken: 'fixture' });

const samples = [
  [
    'Maya Chen',
    'A new cover for the field guide',
    'I put both covers side by side. Can you check the color and type before I send them to the printer?',
    'action',
    'important',
  ],
  [
    'Sam Rivera',
    'Saturday at the farmers’ market',
    'I’ll be near the flower stand at nine. Do you still want to get coffee afterward?',
    'personal',
    'useful',
  ],
  [
    'Kai Patel',
    'Studio move · final floor plan',
    'The sample cabinet fits between the two windows. We can keep the whole wall for prints.',
    'work',
    'important',
  ],
  [
    'The Reading Room',
    'Three small books about the sea',
    'This week we visit an island library, a boatyard and the last lighthouse keeper on the coast.',
    'newsletter',
    'useful',
  ],
  [
    'Inez James',
    'Review notes from yesterday',
    'Thanks for the walkthrough. I made a short list of the changes we discussed.',
    'work',
    'useful',
  ],
  [
    'Westline Rail',
    'Your ticket for Friday',
    'Your seat is reserved in carriage 4. The train leaves at 10:35 from the main station.',
    'transaction',
    'other',
  ],
  [
    'Noah Park',
    'Where to meet for the hike',
    'Let’s use the north trailhead. The bridge on the south trail is still closed.',
    'personal',
    'useful',
  ],
  [
    'Lena Morales',
    'Photo credits',
    'I checked the names against the prints. The list is ready for your review.',
    'action',
    'important',
  ],
  [
    'City Library',
    'Two holds are ready',
    'You can collect your books from the front desk this week.',
    'notification',
    'other',
  ],
  [
    'Alex Morgan',
    'Print order',
    'I added a copy of the print order to our shared folder.',
    'work',
    'useful',
  ],
];

for (const [index, [name, subject, snippet, category, importance]] of samples.entries()) {
  const id = 'sample-' + index;
  const email = [2, 4, 7, 9].includes(index) ? second : account;
  const sender = name.split(' ')[0].toLowerCase() + '@example.net';
  const labels = index === 9 ? ['SENT'] : ['INBOX'];
  if ([0, 1, 3, 7].includes(index)) labels.push('UNREAD');
  if (index === 0) labels.push('STARRED');
  const from = name + ' <' + sender + '>';
  upsertEmails(
    db,
    email,
    [
      {
        id,
        threadId: id,
        from: index === 9 ? email : from,
        to: index === 9 ? sender : email,
        labels,
        subject,
        snippet,
        date: ago([6, 24, 43, 80, 155, 340, 890, 1450, 1640, 1910][index]),
        headers: {
          'message-id': '<' + id + '@example.net>',
          cc: index === 0 ? 'Robin <robin@example.net>' : '',
        },
        bodyText:
          'Hi Alex,\n\n' +
          snippet +
          (index === 0
            ? '\n\nI prefer the blue version. The smaller title leaves more room for the woodcut. The printer needs the final file by Friday.\n\nYou can see the proofs at https://example.org/proofs.'
            : '') +
          '\n\n' +
          name.split(' ')[0],
        attachments: [0, 4].includes(index)
          ? [
              {
                partId: '1',
                filename: index === 0 ? 'Print specifications.txt' : 'Review.txt',
                size: 25,
                mimeType: 'text/plain',
                gmailAttachmentId: 'fixture',
                inline: false,
              },
            ]
          : [],
      },
    ],
    { downloadAttachments: false }
  );
  if (index !== 9)
    saveClassification(db, email, id, {
      category,
      importance: importance as 'important' | 'useful' | 'other',
      hasActionItem: index === 0,
      actionItemProbability: 1,
      hasReminder: false,
      reminderProbability: 0,
      model: 'fixture',
      categoryConfidence: 1,
      importanceConfidence: 1,
      categoryProbabilities: {},
      importanceProbabilities: {},
    });
}
upsertEmails(db, account, [
  {
    id: 'before',
    threadId: 'sample-0',
    subject: samples[0][1],
    from: account,
    to: 'maya@example.net',
    date: ago(260),
    labels: ['SENT'],
    bodyText: 'Can we try the cover with a smaller title?',
    headers: { 'message-id': '<before@example.org>' },
  },
  {
    id: 'archived',
    subject: 'An archived message',
    from: 'Rin <rin@example.net>',
    date: ago(2400),
    labels: [],
    bodyHtml: '<p>The <b>walnut</b> frame is ready.</p>',
  },
]);
saveEmailExtraction(db, account, 'sample-0', {
  model: 'fixture',
  actionItems: [{ title: 'Choose a cover for the field guide', details: null, dueAt: null }],
  reminders: [],
});
// The preview streams attachment bytes from the mock. It never writes to the real attachment directory.
db.exec("UPDATE email_attachments SET removed_at = 'fixture'");
replaceContacts(db, account, [
  {
    displayName: 'Maya Chen',
    resourceName: 'people/maya',
    emails: ['maya@example.net'],
    phones: ['+1 555 0100'],
    organization: 'Field Press',
  },
]);
// A morning event outside the normal cache tests navigation to a remote range.
const nextIssue = new Date();
nextIssue.setDate(nextIssue.getDate() + 90);
nextIssue.setHours(8, 30, 0, 0);
replaceCalendars(
  db,
  account,
  [
    {
      calendarId: 'primary',
      summary: 'Personal',
      timeZone: null,
      backgroundColor: '#4575c6',
      selected: true,
    },
  ],
  [
    {
      calendarId: 'primary',
      eventId: 'review',
      summary: 'Cover review',
      description: 'Choose the final print.',
      location: 'Studio',
      startAt: ago(-5),
      endAt: ago(-35),
      allDay: false,
      status: 'confirmed',
      htmlLink: null,
      meetingLink: 'https://meet.google.com/abc-defg-hij',
      organizer: 'maya@example.net',
      attendees: [account],
      responseStatus: 'needsAction',
    },
    {
      calendarId: 'primary',
      eventId: 'next-issue',
      summary: 'Plan the next issue',
      description: null,
      location: 'Studio',
      startAt: nextIssue.toISOString(),
      endAt: new Date(nextIssue.getTime() + 60 * 60 * 1000).toISOString(),
      allDay: false,
      status: 'confirmed',
      htmlLink: null,
      organizer: account,
      attendees: [],
      responseStatus: null,
    },
  ]
);
const project = createPimCategory(db, 'Publishing');
createNote(db, {
  title: 'Field guide',
  body: 'Compare the proofs on **recycled paper**.',
  categoryId: project.id,
});
createTodo(db, {
  title: 'Pick up the proofs',
  description: 'Ask for both ink samples.',
  categoryId: project.id,
});

let reviewResponse = 'needsAction';
const google = (async (owner, url, options) => {
  if (url.endsWith('/primary/events/review') && owner.email === account) {
    if (options?.method === 'PATCH') {
      const data = options.data as { attendees: { responseStatus: string }[] };
      reviewResponse = data.attendees[0].responseStatus;
    }
    return {
      id: 'review',
      etag: 'preview',
      attendees: [{ email: account, self: true, responseStatus: reviewResponse }],
    };
  }
  if (url.endsWith('/attachments/fixture'))
    return { data: Buffer.from('Paper weight: 120 g/sq m.').toString('base64url') };
  if (url.endsWith('/send')) return { id: 'sent-' + crypto.randomUUID() };
  if (url.endsWith('/modify') || url.endsWith('/trash')) return {};
  // Forward uses the original Gmail payload, including its attachments.
  const match = /\/messages\/([^/]+)$/.exec(url);
  if (match) {
    const id = decodeURIComponent(match[1]);
    const row = getEmailRowId(db, owner.email, id);
    const mail = row && getThreadEmails(db, row, owner.email).find((item) => item.gmailId === id);
    if (mail) {
      const headers = {
        ...mail.headers,
        'message-id': mail.headers?.['message-id'] || '<' + id + '@example.net>',
        from: mail.fromAddress,
        to: mail.toAddresses,
        subject: mail.subject,
        date: mail.messageDate ?? new Date(mail.sortTime).toUTCString(),
      };
      const text = mail.bodyText || mail.bodyHtml || '';
      return {
        id,
        threadId: mail.threadId,
        labelIds: mail.labels,
        snippet: mail.snippet,
        payload: {
          mimeType: 'multipart/mixed',
          headers: Object.entries(headers).map(([name, value]) => ({ name, value })),
          parts: [
            {
              partId: '0',
              mimeType: mail.bodyText ? 'text/plain' : 'text/html',
              body: { data: Buffer.from(text).toString('base64url') },
            },
            ...(mail.attachments ?? []).map((file, i) => ({
              partId: String(i + 1),
              mimeType: file.mimeType,
              filename: file.filename,
              body: { attachmentId: 'fixture', size: file.size },
            })),
          ],
        },
      };
    }
  }
  throw new Error('The preview does not use Google.');
}) as typeof googleApiRequest;

setInterval(() => void wakeDueSnoozes(db, Date.now(), google), 5_000).unref();

// Exercise the real tools and streaming contract without a model or provider key.
const previewChat: ChatDependencies = {
  apiKey: 'preview',
  check: async () => true,
  stream: ((options) => {
    const id = Number(/Message (\d+) was open/.exec(String(options.instructions))?.[1]);
    const question = String(options.messages?.at(-1)?.content ?? '')
      .trim()
      .toLowerCase();
    const draft = question === 'draft a reply';
    const answer = id
      ? 'Sample response for the selected message [' + id + '].'
      : 'This is a preview. Select a message and start a new chat to see a source link.';
    return {
      partialOutputStream: (async function* () {
        if (id) {
          const context = { toolCallId: 'preview', messages: [], context: {} };
          const toolCall = { toolName: 'read', toolCallId: 'preview', input: { id } };
          await options.onToolExecutionStart?.({ toolCall } as never);
          const output = await options.tools!.read.execute!(
            { id, offset: 0, length: 100 },
            context
          );
          await options.onToolExecutionEnd?.({
            toolCall,
            toolOutput: { type: 'tool-result', output },
          } as never);
          if (draft) {
            await options.tools!.createReplyDraft.execute!(
              {
                id,
                text: 'Thank you for sending this. I will review it today.',
                replyAll: false,
              },
              context
            );
          }
        }
        yield { answer: 'Sample' };
        yield { answer };
      })(),
      output: Promise.resolve({ answer, sourceIds: id ? [id] : [] }),
    };
  }) as ChatDependencies['stream'],
};

const server = Bun.serve({
  hostname: '127.0.0.1',
  idleTimeout: 60,
  port: Number(process.argv[2] ?? 0),
  fetch(request) {
    const operation = /^\/api\/v1\/([a-z]+)$/.exec(new URL(request.url).pathname)?.[1];
    if (request.method !== 'POST' || !operation) return new Response('Not found', { status: 404 });
    return handleNativeRequest(request, operation, {
      database: db,
      token: 'preview',
      chat: previewChat,
      google,
      wakeOutbox() {
        setTimeout(() => void sendNextDraft(db, google), 10500);
      },
    });
  },
});
console.log(server.url.href);
