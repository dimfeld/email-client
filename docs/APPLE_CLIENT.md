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

**Keep this token private.** It grants access to all the mail and organizer data on the server. It also permits mail changes and sending. The app stores the token in Keychain. It does not need your Google credentials or API keys.

For remote access, use a private HTTPS endpoint with a certificate that the device trusts. Forward only `/api/v1/` to the local server. Preserve the `Authorization` and `X-Email-Check-Server` headers. Allow enough request space for base64 file data. Keep the web UI and its other routes private. The native token protects only the native API. The client rejects redirects and accepts plain HTTP only on loopback.

To rotate the token, change it on the server and restart the server. In each app, select **Settings → Update Token**. The app checks the database identity before it uses the new token. If the database identity changes, check the address. Review local drafts and pending changes before you disconnect. The app will not replay them against another database.

## Use the offline cache

- Each sync saves up to 100 conversations **per account and per mailbox** by default. The mailboxes are Inbox, Starred, Snoozed, Sent and All Mail. The app keeps one copy of a conversation that appears in several lists. Select a limit from 50 to 1,000 in **Settings**.
- Use **Load Older Mail** to get more conversations. Use **Pin for Offline Use** to keep a conversation outside the normal limits. The app reserves up to 500 extra places for pins, older pages and recent changes. Pins take priority. A pin is local to this device. A star syncs to Gmail.
- Open an attachment while connected to save its contents. Look for **Saved offline**. You can also pin a conversation and select **Save All Files**. The app shows the download size first. It saves files from all messages in the conversation. If a download stops, select **Save All Files** again to get the remaining files. If a sync removes the conversation or the file from the server, the app also removes its saved copy.
- Search runs on the device first. Try `"field guide"`, `from:example.org`, `to:alex@example.org`, `in:starred` or `after:2026-01-01 before:2026-02-01`. Dates use UTC. **Search All Mail on Server** searches the server's local mail when more mail is available.
- The reader shows text and links. It does not load remote images. Earlier messages and quoted text can be expanded. The organizer provides read-only copies of contacts, notes, to-dos and calendar events. The calendar window starts 14 days before the server's UTC date and includes the next 60 days.
- The app refreshes while active, when you return to it and when a connection returns. **Work Offline** stops new sync requests and stays on across launches. Turn it off to resume. You can also pull to refresh or select **Sync Now**. Allow the app to finish syncing before you close it.

With a hardware keyboard, use these shortcuts in the mail view. Text fields keep their usual keys.

| Keys                        | Action                                         |
| --------------------------- | ---------------------------------------------- |
| C                           | Compose                                        |
| Command-F                   | Search mail                                    |
| R / A / F                   | Reply / reply all / forward the latest message |
| J / K                       | Select the next / previous conversation        |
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

## Changes and delivery

Read status, stars, archive, move to inbox, snooze, cancel snooze and move to Trash work on saved conversations. After you archive or move a conversation to Trash, select **Undo** within eight seconds to restore it. The app waits for this period to end before it sends the change. The app records the affected message IDs. A reply that arrives later stays separate from the pending change. A snooze that expires before it reaches the server has no effect.

Open **Settings → Pending Changes** to review a rejected action. Retry after you fix the account connection or remove the pending change. Removing a pending change cannot reverse a change that Gmail already accepted.

The composer saves drafts and files on this device. New mail, replies and forwards support plain text and attachments. Select up to 100 files with a combined size of 25 MiB or less. The server checks the final encoded message against the Gmail size limit. Forwarding includes the original attachments.

**Send When Online** authorizes delivery at the next connection. Use **Undo Send** to return a waiting message to local drafts. After the server queues a message, its 10-second undo period starts. A successful server undo leaves an editable draft in the web app. A server submission can still send after you close the app or disconnect the device. If the status says **Check Sent mail**, check the web outbox and Gmail Sent before you send another copy.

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
| `threads`                    | Return up to 25 changed conversations in one request.                   |
| `list`                       | Page through a mailbox or search server mail.                           |
| `library`                    | Return the current organizer data.                                      |
| `attachment`                 | Read a file by account, message and attachment ID.                      |
| `change`                     | Apply a change to the specified Gmail message IDs.                      |
| `submit`, `delivery`, `undo` | Queue a message, check delivery or cancel a send.                       |

The client commits each page to SQLite. It prunes older mail after a full sync. If a request fails, the next sync can continue from the pages already on disk. The server records request IDs for changes and sends so the client can retry a lost response without repeating a completed action.
