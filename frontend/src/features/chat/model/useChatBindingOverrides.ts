import { computed, ref } from 'vue';
import type { ChatBindingOption, ChatBindingOverride } from '@/features/chat/types';

type Target = Pick<ChatBindingOption, 'kind' | 'binding_id'>;
const keyOf = ({ kind, binding_id }: Target) => `${kind}:${binding_id}`;

export function useChatBindingOverrides() {
  const original = ref<ChatBindingOption[]>([]);
  const selection = ref(new Map<string, boolean | null>());
  const options = computed(() => original.value.map((row) => {
    const override = selection.value.get(keyOf(row)) ?? null;
    return override === row.override_enabled ? row : { ...row, override_enabled: override, effective_enabled: override ?? row.base_enabled };
  }));
  const changes = computed<ChatBindingOverride[]>(() => original.value.flatMap((row) => {
    const enabled = selection.value.get(keyOf(row)) ?? null;
    return enabled === row.override_enabled ? [] : [{ kind: row.kind, binding_id: row.binding_id, enabled }];
  }));

  function hydrate(rows: ChatBindingOption[], preserveDraft = false) {
    const edits = new Map(preserveDraft ? changes.value.map((row) => [keyOf(row), row] as const) : []);
    original.value = rows;
    selection.value = new Map(rows.map((row) => {
      const key = keyOf(row);
      const edit = edits.get(key);
      return [key, edit ? edit.enabled : row.override_enabled];
    }));
  }

  function set({ kind, binding_id, enabled }: ChatBindingOverride) {
    const key = keyOf({ kind, binding_id });
    if (selection.value.has(key)) selection.value.set(key, enabled);
  }

  function accept(submitted: ChatBindingOverride[]) {
    const writes = new Map(submitted.map((row) => [keyOf(row), row]));
    original.value = original.value.map((row) => {
      const write = writes.get(keyOf(row));
      return write ? { ...row, override_enabled: write.enabled, effective_enabled: write.enabled ?? row.base_enabled } : row;
    });
  }

  return { options, changes, hydrate, set, accept, cancel: () => hydrate(original.value) };
}
