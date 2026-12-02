import { ref, shallowRef, type Ref } from 'vue';
import { getApiErrorMessage } from '@/api/client';
import { jsonApiCreate, jsonApiDelete, jsonApiUpdate, relationshipId, toIntId, type JsonApiResource } from '@/api/jsonApi';

export type PersonalBinding = { id: number; targetId: number; enabled: boolean; sequence: number };

/** Personal additions are saved independently, never through an update of the shared bot. */
export function usePersonalBotBindings(botId: Readonly<Ref<number | undefined>>, target: 'tool_instance' | 'knowledge_block') {
  const type = target === 'tool_instance' ? 'bot-user-tool-bindings' : 'bot-user-knowledge-blocks';
  const path = `/api/ash/${type}`;
  const field = `${target}_id`;
  const rows = shallowRef<PersonalBinding[]>([]);
  const saving = ref(false);
  const error = ref('');
  const sort = (items: PersonalBinding[]) => [...items].sort((a, b) => a.sequence - b.sequence || a.id - b.id);

  function hydrate(resources: JsonApiResource[]) {
    rows.value = sort(resources.flatMap((resource) => {
      const id = toIntId(resource.id);
      const attrs = resource.attributes ?? {};
      const targetId = relationshipId(resource, target) ?? toIntId(String(attrs[field] ?? ''));
      return id && targetId ? [{ id, targetId, enabled: attrs.enabled === true, sequence: Number(attrs.sequence ?? 0) }] : [];
    }));
  }

  async function write(operation: (id: number, current: () => boolean) => Promise<void>) {
    const id = botId.value;
    if (!id || saving.value) return;
    const current = () => botId.value === id;
    saving.value = true;
    error.value = '';
    try {
      await operation(id, current);
    } catch (cause) {
      if (current()) error.value = getApiErrorMessage(cause, 'Failed to save personal additions.');
    } finally {
      saving.value = false;
    }
  }

  async function add(targetIds: number[]) {
    await write(async (bot_id, current) => {
      for (const targetId of new Set(targetIds)) {
        if (!current()) return;
        if (rows.value.some((row) => row.targetId === targetId)) continue;
        const sequence = (rows.value.at(-1)?.sequence ?? -16) + 16;
        const result = await jsonApiCreate(path, type, { bot_id, [field]: targetId, enabled: true, sequence });
        const id = toIntId(result.data.id);
        if (id && current()) rows.value = sort([...rows.value.filter((row) => row.id !== id), { id, targetId, enabled: true, sequence }]);
      }
    });
  }

  async function patch(id: number, changes: Partial<Pick<PersonalBinding, 'sequence' | 'enabled'>>, current: () => boolean) {
    if (!current()) return;
    await jsonApiUpdate(path, type, id, changes);
    if (current()) rows.value = sort(rows.value.map((row) => row.id === id ? { ...row, ...changes } : row));
  }

  function toggle(id: number, enabled: boolean) {
    return write(async (_bot, current) => patch(id, { enabled }, current));
  }

  function move(id: number, delta: number) {
    return write(async (_bot, current) => {
      const items = rows.value;
      const index = items.findIndex((row) => row.id === id);
      const to = index + delta;
      if (index < 0 || Math.abs(delta) !== 1 || to < 0 || to >= items.length) return;
      const boundary = delta < 0 ? to : to + 1;
      const left = items[boundary - 1]?.sequence;
      const right = items[boundary]?.sequence;
      const slot = left == null ? right - 16 : right == null ? left + 16 : Math.max(left + 1, Math.floor((left + right) / 2));
      // Open a gap in dense legacy sequences, starting at the far end so a
      // failed PATCH cannot accidentally reorder the existing items.
      const shifts: Array<{ id: number; sequence: number }> = [];
      let next = slot + 1;
      for (const item of items.slice(boundary)) {
        if (item.sequence >= next) break;
        shifts.push({ id: item.id, sequence: next++ });
      }
      for (const item of shifts.reverse()) await patch(item.id, { sequence: item.sequence }, current);
      await patch(id, { sequence: slot }, current);
    });
  }

  function remove(id: number) {
    if (!window.confirm('Remove this personal addition from all your chats with this bot?')) return;
    return write(async (_bot, current) => {
      await jsonApiDelete(path, id);
      if (current()) rows.value = rows.value.filter((row) => row.id !== id);
    });
  }
  return { rows, saving, error, hydrate, add, toggle, move, remove };
}
