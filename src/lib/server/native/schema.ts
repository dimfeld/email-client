import type { DatabaseSync } from 'node:sqlite';

// A change on any connection, including an import in another process, must invalidate
// the device copy. Wall-clock timestamps can repeat within a transaction.
const installed = new WeakSet<DatabaseSync>();

export function installNativeSync(db: DatabaseSync) {
  if (installed.has(db)) return;
  db.exec('BEGIN IMMEDIATE');
  try {
    db.exec(`
      CREATE TABLE IF NOT EXISTS native_state (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        server_id TEXT NOT NULL,
        library_revision INTEGER NOT NULL DEFAULT 0
      );
      INSERT OR IGNORE INTO native_state (id, server_id) VALUES (1, lower(hex(randomblob(16))));
      CREATE TABLE IF NOT EXISTS native_receipts (
        id TEXT PRIMARY KEY,
        digest TEXT NOT NULL,
        result_id INTEGER,
        completed_at INTEGER NOT NULL
      ) WITHOUT ROWID;
      CREATE INDEX IF NOT EXISTS threads_recent_account
        ON threads(account_email, latest_sort_time DESC, latest_email_id DESC);
      CREATE INDEX IF NOT EXISTS snoozes_thread ON snoozes(account_email, thread_key);
    `);
    if (
      !db
        .prepare('PRAGMA table_info(native_receipts)')
        .all()
        .some((row) => row.name === 'result_id')
    ) {
      db.exec('ALTER TABLE native_receipts ADD COLUMN result_id INTEGER');
    }
    if (
      !db
        .prepare('PRAGMA table_info(threads)')
        .all()
        .some((row) => row.name === 'native_revision')
    ) {
      db.exec("ALTER TABLE threads ADD COLUMN native_revision TEXT NOT NULL DEFAULT ''");
    }
    // The thread triggers replace a row when membership, labels or order change.
    // An edit to a message body or its classification can keep that row in place.
    for (const [event, table] of [
      ['INSERT', 'threads'],
      ['UPDATE', 'emails'],
    ]) {
      db.exec(`CREATE TRIGGER IF NOT EXISTS native_${table}_${event} AFTER ${event} ON ${table} BEGIN
        UPDATE threads SET native_revision = lower(hex(randomblob(12)))
          WHERE account_email = new.account_email AND thread_key = new.thread_key;
      END;`);
    }
    for (const event of ['INSERT', 'UPDATE', 'DELETE']) {
      const ref = event === 'DELETE' ? 'old' : 'new';
      db.exec(`CREATE TRIGGER IF NOT EXISTS native_attachment_${event}
        AFTER ${event} ON email_attachments BEGIN
          UPDATE threads SET native_revision = lower(hex(randomblob(12)))
            WHERE (account_email, thread_key) =
              (SELECT account_email, thread_key FROM emails WHERE id = ${ref}.email_id);
        END;`);
      for (const table of [
        'contacts',
        'other_contacts',
        'calendars',
        'calendar_events',
        'ignored_calendar_invites',
        'notes',
        'todos',
        'pim_categories',
      ]) {
        db.exec(`CREATE TRIGGER IF NOT EXISTS native_${table}_${event} AFTER ${event} ON ${table} BEGIN
          UPDATE native_state SET library_revision = library_revision + 1 WHERE id = 1;
        END;`);
      }
    }
    db.exec('COMMIT');
    installed.add(db);
  } catch (error) {
    db.exec('ROLLBACK');
    throw error;
  }
}

export function nativeState(db: DatabaseSync) {
  const row = db
    .prepare('SELECT server_id, library_revision FROM native_state WHERE id = 1')
    .get()!;
  const day = new Date().toISOString().slice(0, 10);
  return {
    serverId: String(row.server_id),
    libraryVersion: `organizer1/${day}-${row.library_revision}`,
    day,
  };
}
