# Email Check for Mac, iPhone and iPad

Use the SwiftUI app on macOS 14 or later, iOS 17 or later, or iPadOS 17 or later. One device connects to one Email Check server at a time. That server manages Google sign-in, mail import, classification and delivery. The web app keeps its existing offline behavior.

## Run the app

Open [EmailCheck.xcodeproj](../apple/EmailCheck.xcodeproj) in Xcode 16 or later. Select the **EmailCheck** scheme. Choose **My Mac** or an iPhone or iPad simulator and press **Command-R**.

To build a release for your Mac and install it in `~/Applications`, run `./scripts/install-mac-app.sh`. The script replaces an existing Email Check app after the build succeeds. Quit the app before you install the new version.

For a physical device, select the **EmailCheck** target. Open **Signing & Capabilities**, select your development team and use a bundle identifier that your team can sign. Keep the identifier stable so the app can find its saved data after an update.

### Try a sample mailbox

You can try the app without a Google account. Run these commands from the repository root.

```sh
bun --no-env-file install --frozen-lockfile
bun --no-env-file scripts/native-preview.ts
```

The script prints a loopback address with a free port. Enter that address and the token `preview` in the Mac app or simulator. The script uses sample mail in memory and a local substitute for Google. It cannot send real mail.

1. Wait for **Synced**. Open the field guide conversation. Select **Pin for Offline Use** from the conversation menu, then select **Save All Files**.
2. Open **Settings** and enable **Work Offline**. Quit and reopen the app. Search for `woodcut` and open the saved file.
3. Archive a message or queue a reply. Use **Undo Send** to cancel it, or turn off **Work Offline** to try sync.
4. Select **Settings → Disconnect** in the sample app. Stop the script with **Control-C**.

Each new preview process creates a new database. If you stop it before disconnecting, you can still read the saved copy. Disconnect the sample account before you connect to a new preview or your own server.

## Connect to your mail

1. Follow the [server setup](../README.md#setup) and connect the Google accounts in the web app.
2. Generate a private token, for example with `openssl rand -hex 32`. Set `EMAIL_CHECK_CLIENT_TOKEN` to that value in the server environment. Use the updated server code and restart the server. An empty token disables the API.
3. Enter the **base address** and token in the Apple app. The app adds `/api/v1/` to this address. Use `http://127.0.0.1:3000` for a server on the same Mac with the default port. A physical phone or tablet needs a reachable HTTPS address.
4. Wait for **Synced**. Open **Settings** to check the time of the last full sync, account status and the number of saved conversations.

**Keep this token private.** It grants access to all the mail and organizer data on the server. It also permits edits, mail delivery and replies to calendar invitations. The app stores the token in Keychain. It does not need your Google credentials or API keys.

For remote access, use a private HTTPS endpoint with a certificate that the device trusts. Forward only `/api/v1/` to the local server. Preserve the `Authorization` and `X-Email-Check-Server` headers. Allow enough request space for base64 file data. Keep the web UI and its other routes private. The native token protects only the native API. The client rejects redirects and accepts plain HTTP only on loopback.

To rotate the token, change it on the server and restart the server. In each app, select **Settings → Update Token**. The app checks the database identity before it uses the new token. If the database identity changes, check the address. Review local drafts and pending changes before you disconnect. The app will not replay them against another database.

## Use the offline cache

- Each sync saves up to 100 conversations **per account and per mailbox** by default. The mailboxes are Inbox, Starred, Snoozed, Sent and All Mail. The app keeps one copy of a conversation that appears in several lists. Select a limit from 50 to 1,000 in **Settings**.
- Use **Load Older Mail** to get more conversations. Use **Pin for Offline Use** to keep a conversation outside the normal limits. The app reserves up to 500 extra places for pins, older pages and recent changes. Pins take priority. A pin is local to this device. A star syncs to Gmail.
- Open an attachment while connected to save its contents. Look for **Saved offline**. You can also pin a conversation and select **Save All Files**. The app shows the download size first. It saves files from all messages in the conversation. If a download stops, select **Save All Files** again to get the remaining files. If a sync removes the conversation or the file from the server, the app also removes its saved copy.
- Search runs on the device first. Try `"field guide"`, `from:example.org`, `to:alex@example.org`, `in:starred` or `after:2026-01-01 before:2026-02-01`. Dates use UTC. **Search All Mail on Server** searches the server's local mail when more mail is available.
- Type part of a name, email address or domain in **Search mail**. Select a suggestion to complete a `from:` filter. For recipients, type `to:` first. For example, `in:starred to:ma` keeps the starred filter. Use the arrow keys and Return to choose a suggestion. Escape closes the list. Offline suggestions use contacts and mail saved on this device.
- The reader shows text and links. You can expand earlier messages and quoted text. On Mac, select **Details** beside the sender to see and copy the From, To and Cc addresses.
- Expand the category on a received message to see classification confidence and the probabilities for action items and reminders. Older messages can have fewer results. A pending classification has no results yet.
- Select **Importance Rules** in a message menu to start a rule with the sender, domain or subject. The app shows which rule matches the message. Use **Settings → Importance Rules** to manage rules by account. The server applies these rules to new messages. Changes need a connection.
- While the app is active, server changes start a sync. The app also checks for changes each minute and when you return to the app or reconnect. **Work Offline** stops the live connection and new sync requests. This setting stays on across launches. Turn it off to resume. You can also pull to refresh or select **Sync Now**.

With a hardware keyboard, use these shortcuts in the mail view. Text fields keep their usual keys.

| Keys                        | Action                                         |
| --------------------------- | ---------------------------------------------- |
| C                           | Compose                                        |
| Command-F                   | Search mail                                    |
| R / A / F                   | Reply / reply all / forward the latest message |
| J / K                       | Select the next / previous conversation        |
| X                           | Select or deselect the current conversation    |
| Escape                      | End selection mode                             |
| Right / Left Arrow          | Move focus to the message / list               |
| Up / Down Arrow             | Scroll the message when it has focus (Mac)     |
| Page Up / Page Down         | Scroll the message by one page (Mac)           |
| Home / End                  | Go to the start / end of the message (Mac)     |
| E                           | Archive                                        |
| S                           | Add or remove a star                           |
| U                           | Mark as read or unread                         |
| Z                           | Snooze or cancel snooze                        |
| Delete / Backspace          | Move to Trash                                  |
| Control-0                   | Show all accounts                              |
| Control-1 through Control-9 | Select an account in menu order                |

Command-N also opens the composer. On iPhone and iPad, swipe a row for common actions. The conversation menu includes pinning and snooze controls.

On Mac, use **File → New Message** or **File → Drafts & Outbox** from any view. In Notes and To-dos, Command-N creates a note or starts a to-do. Use Command-Comma to open Settings. Use Control-Backslash to show or hide Chat. The **View** menu also has commands for Chat and the mail schedule.

## View the daily schedule in Mail

Wide Mac and iPad windows show the schedule beside the reader. Use **Hide Schedule** or **Show Schedule** in the status bar. On iPhone and in narrow windows, **Show Schedule** opens a sheet. You can also open the schedule from the reader. The app keeps the day and event when you resize the window.

Use the arrows, **Today** or the date picker to change days. The schedule uses the device time zone. All-day events appear above the hours. Select a time block or **Invitations** to open event details. Check the account before you confirm a response.

The schedule follows the mail account filter. Use **Calendars** to show or hide calendars. The full calendar uses the same choices and saved events. Select **Calendar** to open the full view on the selected day, or **Contacts** to open the address book.

## Chat with email

Select **Chat with Email** in the mail, notes or to-do list. Use **Ask About This Message** in a message menu to select an earlier message. Check the account and the item above the conversation. You can remove the item before your first question. Changing the account starts a new chat.

Ask a question or select **Triage Inbox**. You can ask follow-up questions. **Stop** cancels the request. Changes that already completed stay in effect. Select **New Chat** to clear the conversation. The app keeps completed turns in window memory only. Chat needs a connection and the server's OpenAI key. OpenAI and, if configured, Jev receive relevant content.

Select a citation to open the source message. The agent can change mail, notes and to-dos at your request. Select **Review reply draft** to check a proposed reply and its files in the composer. Only you can confirm delivery. In the sample mailbox, select a message and enter **Draft a reply** to try this with a simulated response.

## Use the organizer

Select **To-dos**, **Notes**, **Calendar** or **Contacts** in the sidebar. On iPhone, go back from the message list to show the sidebar. On Mac and iPad, select an item to see its details beside the list.

- In **To-dos**, enter a title and select **Add**. Open a to-do to change its title, description, category, due date or time. Use **Scheduled** to see due dates in order. Drag open items within a category to change their order. On iPhone and iPad, select **Edit** first. Expand **Completed** to reopen an item. You can also add a to-do or reminder from an email and use **Open Source Email** to return to the message.
- In **Notes**, select **New Note**. Notes and to-do descriptions use Markdown. Type or paste text, use the formatting buttons and select **Preview** to see the result. Use Command-N to start a note or a to-do in the current view. Use Command-F to search. Mail search also shows matching notes and to-dos.
- Notes and to-dos share categories across accounts. Use the filter menu to select a category. Use **Manage Categories** to add, rename or delete one. If you delete a category, its items move to **Uncategorized**.
- In **Calendar**, select **Day**, **Week** or **Month**. Select a day to see its events. Show or hide calendars by account. This setting applies to this device. Open an invitation to ignore it or choose a response. Check the account and event before you select **Send Response**. Google notifies the guests. If necessary, reconnect the account in the web app to grant calendar access.
- In **Contacts**, search by name, organization, email address or phone number. Select an address to write from the contact's account. Select a phone number to call it. The web app manages Google sync for contacts and calendars.

You can search and read saved items offline. The calendar cache starts 14 days before the server's UTC date and includes the next 60 days. Other dates, edits and invitation responses need a connection. Edits save automatically. Check for **Saved** before you close the app. If a save fails, use **Retry**. If another editor changed the same note, you can save your changes as a copy or load the latest version.

## Changes and delivery

Select a sender avatar to start selecting conversations. Select the circles to add or remove conversations, or use **Select All** for the visible list. On Mac, you can also use Command-click or Shift-click. Use J and K to move between rows without opening them. Deselect every row or select **Done** to exit selection mode.

Select **Archive** in an inbox view or **Move to Trash** in any view. Archive applies only to messages that were in the inbox when you selected the conversation. New replies stay separate. One **Undo** cancels the group. If a conversation needs review, the other changes can still sync.

Read status, stars, archive, move to inbox, snooze, cancel snooze and move to Trash work on saved conversations. After you archive or move a conversation to Trash, select **Undo** within eight seconds to restore it. The app waits for this period to end before it sends the change. The app records the affected message IDs. A reply that arrives later stays separate from the pending change. A snooze that expires before it reaches the server has no effect.

Open **Settings → Pending Changes** to review a rejected action. Retry after you fix the account connection or remove the pending change. Removing a pending change cannot reverse a change that Gmail already accepted.

### Compose and share drafts

On Mac, select **Show Cc/Bcc** to add copies. Type part of a name or an address in To, Cc or Bcc to see matching contacts. Press Return to move to the next field. Press Command-Return to review the recipients and files before you send.

Use the formatting bar to style text, make lists, insert links or add images. The editor keeps HTML and a plain text copy. Pasted text uses the current format. The editor blocks remote images. You can attach up to 100 files with a total size of 25 MiB. The server checks the final encoded message against the Gmail size limit. Forwarding includes the original attachments.

- The composer saves new drafts and files on this device. To edit a draft in the web app or on another device, select the cloud button and **Save to Server**. These drafts stay in Email Check. They do not sync to Gmail Drafts.
- Open **Drafts** to see local copies and the server outbox for the selected account. Open a shared draft to keep it on this device. Select an attached file to download it for offline use. The server keeps the original file attached even if you cannot open it offline.
- When you close an edited shared draft online, the app saves it on the server. Offline, it keeps your edits on this device. Reopen the draft when you connect and select **Save to Server**. If another editor changed the draft, the app keeps your edits and stops the save or send. Copy any text you want to keep. Select **Remove Local Copy** and open the server version to continue.
- **Discard on Server and Device** deletes the shared draft and its files. **Discard Local Edits Only** leaves the server copy in place.

Check the account, recipients and files before you confirm **Send**. **Send When Online** authorizes delivery at the next connection. Use **Undo Send** to cancel a waiting message. After the server queues a message, its 10-second undo period starts. A successful server undo leaves an editable shared draft. The server can send after you close the app or disconnect the device. If the status says **Check Sent mail**, select **Check Sent Status** in Drafts. Check Gmail Sent before you select **Return to Draft**. The app does not automatically send an uncertain message again.

The app stores its SQLite database in the app's Application Support directory and excludes it from backup. **Clear Saved Mail and Organizer Data** clears local mail, files, pins and organizer data. It preserves local drafts and outgoing attachments. Resolve pending mail changes first. **Disconnect** removes the token, cache, local drafts and pending changes. Neither command deletes server mail.

## Development and checks

The [Swift package](../apple/Package.swift) contains the cache, search index, sync engine and network client. The [app target](../apple/EmailCheck) uses the same source files. It has no third-party Swift dependencies. Install the Bun dependencies first and put `bun` on `PATH` for the Swift integration test.

```sh
swift test --package-path apple
bun --no-env-file test src/lib/server/native/api.test.ts
xcodebuild -project apple/EmailCheck.xcodeproj -scheme EmailCheck -destination 'platform=macOS' build
xcodebuild -project apple/EmailCheck.xcodeproj -scheme EmailCheck -destination 'generic/platform=iOS Simulator' build
```

The [server route](../src/routes/api/v1/%5Boperation%5D/+server.ts) accepts JSON POST requests with a bearer token. The first authenticated request installs the sync tables and revision triggers. The initial `manifest` returns the database identity. Each subsequent request must include that identity in `X-Email-Check-Server`.

| Operation                    | Purpose                                                                 |
| ---------------------------- | ----------------------------------------------------------------------- |
| `manifest`                   | Return accounts, categories, thread versions and the organizer version. |
| `changes`                    | Stream change notices to active clients.                                |
| `chat`                       | Stream chat progress, text, verified references and actions as NDJSON.  |
| `threads`                    | Return up to 25 changed conversations in one request.                   |
| `list`                       | Page through a mailbox or search server mail.                           |
| `domains`                    | Return mail domains for search suggestions in the selected account.     |
| `importance`                 | List, match, save and remove importance rules for one account.          |
| `library`                    | Return the current organizer data.                                      |
| `organizer`                  | Change notes, to-dos, their order or shared categories.                 |
| `events`                     | Get calendar events for a date range of up to 42 days.                  |
| `invitation`                 | Ignore an invitation or send a confirmed response.                      |
| `attachment`                 | Read a file by account, message and attachment ID.                      |
| `change`                     | Apply a change to the specified Gmail message IDs.                      |
| `drafts`                     | List, open, save, download files, discard and manage shared delivery.   |
| `submit`, `delivery`, `undo` | Queue a message, check delivery or cancel a send.                       |

The client commits each page to SQLite. It prunes older mail after a full sync. If a request fails, the next sync can continue from the pages already on disk. The server records request IDs for changes and sends so the client can retry a lost response without repeating a completed action.

Allow server-sent events through the proxy without buffering. The stream sends scope names only. The first event on each connection requests a full revision check. The app combines events that arrive together and downloads only changed mail and organizer data. Draft changes refresh the open draft list. Account changes refresh the open list of importance rules. Polling also covers changes from separate processes and servers without streaming support. APNs alerts operate independently.

The v1 draft contract uses one UUID per draft and the web editor's integer version. A save without a version creates a draft. The client must supply the current version to change, discard or queue an existing draft. An attachment with `onServer: true` references a file in that draft by UUID. New files carry base64 data. A save with an explicit file list removes omitted files. An absent list keeps all files.

Save and queue requests use separate persistent request IDs. The device records the saved version before it requests delivery. Undo Send and recovery apply only to the version you reviewed. For a local send, the server records the queued version with the request ID. If another device queues a new version, open Drafts to review it.

## Mail notifications

1. Enable Push Notifications for the app identifier in your Apple Developer account. In Xcode, use automatic signing with that team. Check that the provisioning profile for each platform includes Push Notifications.
2. Create an APNs key for the development environment. Set the `APNS_*` variables from [.env.example](../.env.example) on the server. Keep the key file private. Use the app's bundle identifier as the topic. The Mac, iPhone and iPad builds use the same topic. Match the server's APNs environment to the apps' signed entitlements.
3. Restart the updated server. Run the updated app on your Mac, iPhone or iPad from Xcode. Open **Settings** and turn on **New Mail Notifications**.
4. Switch to another app. In the web app, open **Settings → Notifications** and select **Send Test Notification**. For a test that opens a conversation when you select the alert, send a new unread message that Jev will mark Important or Useful.

The server groups incoming messages after 15 seconds without a new message. The alert shows the latest sender, subject, and preview. It also shows how many other messages arrived in that group. Apple receives these details in the push payload. Use your system notification settings to control when previews appear on screen.

On iPhone and iPad, the Home Screen badge counts unread Important and Useful messages in the inbox across all connected accounts. It counts each message in a conversation and clears when the count reaches zero. Turn on **New Mail Notifications** in the app and allow **Badges** in the system notification settings.

Expand a mail alert to archive the latest message, mark it read, snooze it for one hour, or add a linked to-do. The app saves these actions in its offline queue. Review them in **Settings → Pending Changes**. A grouped alert applies the action to the latest message in the group.

On iPhone and iPad, iOS can wake Email Check to sync saved mail and pending changes. Allow **Background App Refresh** in iOS Settings. iOS chooses when to run the refresh. **Work Offline** pauses syncing, including background refresh.

For a single message with an authenticated sender, the notification service can use a synced Google contact photo. iOS can apply its person-based Focus rules to these communication notifications. Grouped alerts use the regular mail notification. The conversation list, reader and contacts use the server's avatar lookup for contact photos and domain icons.

## iPhone and iPad integrations

- From another app, select **Share → Email Check**, then choose **New Email**, **New Note** or **New To-do**. Open Email Check and select the item in **Shared Items** to finish the import. Email files become draft attachments. Note and to-do files stay on the device and open from the item's detail view.
- In Shortcuts, use **New To-do** or **Show Important Mail**. Both shortcuts also work through Siri. You can assign them to an Action button on a supported iPhone.
- Use Spotlight to find saved mail, notes and contacts. Search results open the item in Email Check. Control indexing with **Show Saved Items in Spotlight** in app settings.
- From a dated item in a message, open **Add to Apple Apps** to copy it to Apple Calendar or Apple Reminders. Grant access when iOS asks.
- A `mailto:` link opens a draft with the addresses, subject and body from the link. The draft opens for review before sending.

### Sign the extensions and enable default mail

Register the app and both extension identifiers with your Apple developer team. Assign App Group `group.com.dimfeld.EmailCheck` to `com.dimfeld.EmailCheck` and `com.dimfeld.EmailCheck.Share`. Turn on Communication Notifications for the main app and `com.dimfeld.EmailCheck.NotificationService`. Use provisioning profiles that include the configured capabilities.

To make the app available as an iOS default email client, the Apple Developer Account Holder must obtain the [managed default email entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.mail-client). After approval, set `EMAIL_CHECK_IOS_ENTITLEMENTS` to `Config/EmailCheck-DefaultMail.entitlements` in the iOS build. Install the signed app and select it as the default email app in iOS Settings.
