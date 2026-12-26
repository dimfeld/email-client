import type { DatabaseSync } from 'node:sqlite';
import { z } from 'zod';
import { isDateKey } from '$lib/calendar';
import { respondToCalendarInvite } from '../calendar-response';
import { getCalendarEvent, getEmailActionTarget, getEmailRowId, ignoreCalendarInvite } from '../db';
import type { googleApiRequest } from '../google-api';
import { createNote, deleteNote, getNote, NoteConflictError, updateNote } from '../notes';
import {
  createPimCategory,
  deletePimCategory,
  listPimCategories,
  renamePimCategory,
} from '../pim-categories';
import { pimTransaction } from '../pim-schema';
import { createTodo, deleteTodo, getTodo, reorderTodos, updateTodo } from '../todos';
import { ClientError, connectedAccount, operationId, receipt } from './actions';
import { nativeTodos, readLibrary } from './mail';
import { nativeState } from './schema';

const id = z.number().int().positive();
const identifier = z.string().min(1).max(1024);
const item = { id, createdAt: identifier };
const note = { ...item, revision: id };
const categoryId = id.nullable();
const text = z.string().max(2_000_000);
const todoFields = {
  description: text.optional(),
  categoryId: categoryId.optional(),
  dueDate: z.string().nullable().optional(),
  dueTime: z.string().nullable().optional(),
};
const changeSchema = z.discriminatedUnion('action', [
  z.object({ action: z.literal('createCategory'), name: identifier }),
  z.object({ action: z.literal('renameCategory'), id, name: identifier, previousName: identifier }),
  z.object({ action: z.literal('deleteCategory'), id, previousName: identifier }),
  z.object({ action: z.literal('createNote'), title: text, body: text, categoryId }),
  z.object({ action: z.literal('updateNote'), ...note, title: text, body: text, categoryId }),
  z.object({ action: z.literal('deleteNote'), ...note }),
  z.object({
    action: z.literal('createTodo'),
    title: text,
    ...todoFields,
    source: z.object({ account: identifier, message: identifier }).optional(),
  }),
  z.object({
    action: z.literal('updateTodo'),
    ...item,
    ...todoFields,
    title: text.optional(),
    completed: z.boolean().optional(),
  }),
  z.object({ action: z.literal('deleteTodo'), ...item }),
  z.object({ action: z.literal('reorderTodos'), categoryId, ids: z.array(id) }),
]);

export const organizerInput = z.object({
  id: operationId,
  version: identifier,
  change: changeSchema,
});

function applyChange(db: DatabaseSync, change: z.infer<typeof changeSchema>) {
  switch (change.action) {
    case 'createCategory': {
      const category = createPimCategory(db, change.name);
      return { itemId: category.id, categories: listPimCategories(db) };
    }
    case 'renameCategory':
    case 'deleteCategory': {
      if (listPimCategories(db).find((c) => c.id === change.id)?.name !== change.previousName)
        throw new ClientError(409, 'This category changed. Refresh it and try again.');
      if (change.action === 'deleteCategory') {
        deletePimCategory(db, change.id);
        // Deletion moves both notes and to-dos and changes the order of uncategorized items.
        return { itemId: change.id, library: readLibrary(db) };
      }
      renamePimCategory(db, change.id, change.name);
      return { itemId: change.id, categories: listPimCategories(db) };
    }
    case 'createNote': {
      const note = createNote(db, change);
      return { itemId: note.id, note };
    }
    case 'updateNote':
    case 'deleteNote': {
      // SQLite may reuse the last row ID after deletion.
      const note = getNote(db, change.id);
      if (!note || note.createdAt !== change.createdAt || note.revision !== change.revision)
        throw new NoteConflictError('This note changed in another place. Reload it to continue.');
      if (change.action === 'deleteNote') {
        deleteNote(db, change.id);
        return { itemId: change.id };
      }
      return { itemId: change.id, note: updateNote(db, change.id, change, change.revision) };
    }
    case 'createTodo': {
      const { source } = change;
      const sourceEmailId = source ? getEmailRowId(db, source.account, source.message) : null;
      if (source && (!sourceEmailId || !getEmailActionTarget(db, sourceEmailId)))
        throw new ClientError(409, 'The source message is no longer available.');
      const todo = createTodo(db, { ...change, sourceEmailId });
      return { itemId: todo.id, todo: nativeTodos(db, [todo])[0] };
    }
    case 'updateTodo':
    case 'deleteTodo': {
      if (getTodo(db, change.id)?.createdAt !== change.createdAt)
        throw new ClientError(409, 'This to-do no longer exists.');
      if (change.action === 'deleteTodo') {
        deleteTodo(db, change.id);
        return { itemId: change.id };
      }
      const todo = updateTodo(db, change.id, change);
      return { itemId: todo.id, todo: nativeTodos(db, [todo])[0] };
    }
    case 'reorderTodos':
      reorderTodos(db, change.categoryId, change.ids);
      return { itemId: null, todos: nativeTodos(db) };
  }
}

// Return just the edited row for autosave. If the device missed another writer's
// change, give it a complete snapshot before it advances its library version.
export function changeOrganizer(db: DatabaseSync, input: z.infer<typeof organizerInput>) {
  return pimTransaction(db, () => {
    const command = { id: input.id, change: input.change };
    const record = receipt(db, command);
    const stale = input.version !== nativeState(db).libraryVersion;
    const result = record.complete ? { itemId: record.resultId } : applyChange(db, input.change);
    if (!record.complete) record.save(result.itemId);
    const version = nativeState(db).libraryVersion;
    if ((record.complete || stale) && !('library' in result))
      return { version, itemId: result.itemId, library: readLibrary(db) };
    return { version, ...result };
  });
}

const day = z.string().refine(isDateKey);
export const eventsInput = z
  .object({ start: day, end: day })
  .refine(({ start, end }) => start < end && Date.parse(end) - Date.parse(start) <= 42 * 86400000);

const event = { account: identifier, calendarId: identifier, eventId: identifier };
export const invitationInput = z.discriminatedUnion('action', [
  z.object({ action: z.literal('ignore'), ...event }),
  z.object({
    action: z.literal('respond'),
    ...event,
    response: z.enum(['accepted', 'tentative', 'declined']),
    confirmed: z.literal(true),
  }),
]);

export async function changeInvitation(
  db: DatabaseSync,
  input: z.infer<typeof invitationInput>,
  google?: typeof googleApiRequest
) {
  const { account, calendarId, eventId } = input;
  if (input.action === 'ignore') {
    if (!ignoreCalendarInvite(db, account, calendarId, eventId))
      throw new ClientError(409, 'This invitation is no longer pending.');
  } else {
    await respondToCalendarInvite(
      db,
      connectedAccount(db, account),
      calendarId,
      eventId,
      input.response,
      google
    );
  }
  return { event: getCalendarEvent(db, account, calendarId, eventId) };
}
