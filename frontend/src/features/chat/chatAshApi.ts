import {
  jsonApiCreate,
  jsonApiDelete,
  jsonApiUpdate,
  type JsonApiMutationResponse,
} from '@/api/jsonApi';
import type { ChatBindingOverride } from '@/features/chat/types';
import { publishChatChange } from '@/features/chat/chatEvents';

const CHAT_BASE_PATH = '/api/ash/chats';
const CHAT_TYPE = 'chats';

type ChatAttributes = Record<string, unknown>;

function requireChatId(payload: JsonApiMutationResponse): number {
  const id = Number(payload.data?.id);
  if (!Number.isInteger(id) || id <= 0) throw new Error('Missing chat id');
  return id;
}

export async function createChatRecord(attributes: ChatAttributes = {}): Promise<number> {
  const payload = await jsonApiCreate(CHAT_BASE_PATH, CHAT_TYPE, attributes);
  const id = requireChatId(payload);
  publishChatChange({ operation: 'touch', id, patch: attributes, meta: { reason: 'create' } });
  return id;
}

export async function copyChatRecord(sourceChatId: number): Promise<number> {
  const payload = await jsonApiCreate(`${CHAT_BASE_PATH}/${sourceChatId}/copy`, CHAT_TYPE, {});
  const id = requireChatId(payload);
  publishChatChange({ operation: 'touch', id, meta: { reason: 'copy' } });
  return id;
}

export async function continueChatRecord(sourceChatId: number): Promise<number> {
  const payload = await jsonApiCreate(`${CHAT_BASE_PATH}/${sourceChatId}/continue`, CHAT_TYPE, {});
  const id = requireChatId(payload);
  publishChatChange({ operation: 'touch', id, meta: { reason: 'continue' } });
  return id;
}

export async function updateChatRecord(chatId: number, attributes: ChatAttributes & { binding_overrides?: ChatBindingOverride[] }): Promise<void> {
  await jsonApiUpdate(CHAT_BASE_PATH, CHAT_TYPE, chatId, attributes);
  publishChatChange({ operation: 'touch', id: chatId, patch: attributes, meta: { reason: 'update' } });
}

export async function deleteChatRecord(chatId: number): Promise<void> {
  await jsonApiDelete(CHAT_BASE_PATH, chatId);
  publishChatChange({ operation: 'delete', id: chatId });
}
