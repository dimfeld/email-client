import type { DatabaseSync } from 'node:sqlite';
import { z } from 'zod';
import {
  matchImportanceRule,
  normalizeImportanceRule,
  suggestImportanceRulePattern,
} from '$lib/importance-rules';
import { deleteImportanceRule, listImportanceRules, saveImportanceRule } from '../db';
import { ClientError } from './actions';

const identifier = z.string().min(1).max(1024);
const scope = z.object({
  account: identifier,
  source: z.object({ key: identifier, message: identifier }).optional(),
});
const fields = z.object({ kind: z.string(), pattern: z.string(), importance: z.string() });
export const importanceInput = z.discriminatedUnion('action', [
  scope.extend({ action: z.literal('list') }),
  scope.extend({ action: z.literal('save'), rule: fields }),
  scope.extend({
    action: z.literal('remove'),
    rule: fields.extend({ id: z.number().int().positive() }),
  }),
]);

export function importanceRules(db: DatabaseSync, command: z.infer<typeof importanceInput>) {
  const { account, source } = command;
  if (!db.prepare('SELECT 1 FROM accounts WHERE email = ?').get(account))
    throw new ClientError(404, 'This account is no longer available.');
  const row =
    source &&
    db
      .prepare(`SELECT from_address, subject, importance FROM emails
    WHERE account_email = ? AND thread_key = ? AND gmail_id = ? AND deleted_at IS NULL`)
      .get(account, source.key, source.message);
  if (source && !row) throw new ClientError(404, 'This message is no longer available.');

  if (command.action === 'save') {
    const { kind, pattern, importance } = command.rule;
    let rule;
    try {
      rule = normalizeImportanceRule(kind, pattern, importance);
    } catch (error) {
      throw new ClientError(400, error instanceof Error ? error.message : 'Check the rule.');
    }
    saveImportanceRule(db, account, rule);
  } else if (command.action === 'remove') {
    // The row number can be reused, and the web editor can replace a level.
    const rule = command.rule;
    if (
      !listImportanceRules(db, account).some(
        (item) =>
          item.id === rule.id &&
          item.kind === rule.kind &&
          item.pattern === rule.pattern &&
          item.importance === rule.importance
      )
    )
      throw new ClientError(409, 'This rule changed. Refresh the list before removing it.');
    deleteImportanceRule(db, account, rule.id);
  }
  const rules = listImportanceRules(db, account);
  if (!row) return { account, rules };
  const email = { fromAddress: String(row.from_address), subject: String(row.subject) };
  return {
    account,
    rules,
    matched:
      matchImportanceRule({ from: email.fromAddress, subject: email.subject }, rules)?.id ?? null,
    suggestions: {
      sender: suggestImportanceRulePattern('sender', email),
      domain: suggestImportanceRulePattern('domain', email),
      subject: suggestImportanceRulePattern('subject', email),
      importance: row.importance ?? 'important',
    },
  };
}
