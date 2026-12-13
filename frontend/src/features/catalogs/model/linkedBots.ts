import {
  createJsonApiIncludedIndex,
  jsonApiList,
  relatedResource,
  toIntId,
  type JsonApiListResponse,
  type JsonApiResource,
} from '@/api/jsonApi';
import { sortBotsByPreference } from '@/features/bots/model/useBotSortPreference';
import { parseImageAsset } from '@/features/media/image';
import type { Bot } from '@/types/api';

export type BotLinkTarget = 'knowledge_block' | 'tool_instance';
type LinkKind = 'direct' | 'personal' | 'compaction';
type LinkedBot = Bot & { links: { kind: LinkKind; enabled: boolean }[] };

export async function fetchLinkedBots(target: BotLinkTarget, id: number, signal: AbortSignal) {
  const isBlock = target === 'knowledge_block';
  const botFields = { 'fields[bots]': 'name,image' };
  const params = new URLSearchParams({
    [`filter[${target}_id]`]: String(id),
    include: 'bot',
    ...botFields,
  });
  const [bindings, personal, compaction] = await Promise.all([
    jsonApiList(isBlock ? '/api/ash/bot-knowledge-blocks' : '/api/ash/bot-tool-bindings', params, { signal }),
    jsonApiList(isBlock ? '/api/ash/bot-user-knowledge-blocks' : '/api/ash/bot-user-tool-bindings', params, { signal }),
    isBlock ? jsonApiList('/api/ash/bots', new URLSearchParams({
      'filter[handoff_message_block_id]': String(id),
      ...botFields,
    }), { signal }) : null,
  ]);

  const bots = new Map<number, LinkedBot>();
  function add(bot: JsonApiResource | null, kind: LinkKind, enabled = true) {
    const botId = toIntId(bot?.id);
    if (!bot || !botId) return;
    const row: LinkedBot = bots.get(botId) ?? {
      id: botId,
      name: String(bot.attributes?.name || ''),
      image: parseImageAsset(bot.attributes?.image),
      links: [],
    };
    row.links.push({ kind, enabled });
    bots.set(botId, row);
  }

  function addBindings(payload: JsonApiListResponse, kind: LinkKind) {
    const index = createJsonApiIncludedIndex(payload.included);
    for (const binding of payload.data) {
      add(relatedResource(binding, 'bot', index), kind, binding.attributes?.enabled !== false);
    }
  }

  addBindings(bindings, 'direct');
  addBindings(personal, 'personal');
  for (const bot of compaction?.data ?? []) add(bot, 'compaction');
  return sortBotsByPreference([...bots.values()], 'name');
}
