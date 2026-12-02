<template>
  <div class="stack">
    <p v-if="personal" class="muted">Personal additions apply only to your chats with this bot. Changes are saved immediately.</p>
    <p v-else class="muted">Enabled items are on by default in chats with this bot.</p>
    <p v-if="isNew" class="muted">Tool bindings will be saved when you save the bot.</p>

    <p v-if="toolBindingsLoading" class="muted">Loading…</p>
    <p v-if="toolBindingsError" class="error-text">{{ toolBindingsError }}</p>

    <ToolBindingsCard
      v-if="!toolBindingsLoading"
      :title="title ?? 'Tool bindings'"
      :items="displayToolBindings"
      :toolLabel="toolBindingLabel"
      :toolText="toolBindingText"
      :toolType="toolBindingType"
      :toolIsOutlet="toolBindingIsOutlet"
      :toolIsOnline="toolBindingIsOnline"
      emptyText="No tools attached."
      toggleLabel="enabled"
      :openable="true"
      :readonly="sharedReadonly"
      :addDisabled="toolLibraryLoading || toolBindingsSaving || sharedReadonly"
      :toggleDisabled="() => toolBindingsSaving"
      :actionsDisabled="() => toolBindingsSaving"
      @add="openToolBindingPicker"
      @open="(toolInstanceId) => emit('open-tool-editor', toolInstanceId)"
      @toggle="(binding, enabled) => emit('toggle-tool-binding', binding.id, enabled)"
      @move="(binding, delta) => emit('move-tool-binding', binding.id, delta)"
      @remove="(id) => emit('remove-tool-binding', id)"
    >
      <template #note>
        <p v-if="toolLibraryError" class="error-text" style="margin: 0">{{ toolLibraryError }}</p>
      </template>
    </ToolBindingsCard>

    <ToolBindingPickerModal
      v-model:open="toolBindingPickerOpen"
      v-model:selected="newToolInstanceIds"
      title="Add tool binding"
      :tools="selectableTools ?? toolLibrary"
      :disabledToolIds="linkedToolInstanceIds"
      :loading="toolLibraryLoading"
      :saving="toolBindingsSaving"
      :error="toolLibraryError"
      @confirm="confirmToolBindings"
    />
  </div>
</template>

<script setup lang="ts">
import { computed, ref, watch } from 'vue';

import ToolBindingPickerModal from '@/components/ToolBindingPickerModal.vue';
import ToolBindingsCard from '@/components/ToolBindingsCard.vue';
import type { BotToolBindingRow } from '@/features/catalogs/model/useBotToolBindings';
import { markShadowedToolBindings } from '@/features/tools/model/toolBindings';
import type { ToolInstanceOption } from '@/types/api';

const props = defineProps<{
  title?: string;
  personal?: boolean;
  isNew: boolean;
  sharedReadonly: boolean;
  resetKey: string | number;
  toolLibrary: ToolInstanceOption[];
  selectableTools?: ToolInstanceOption[];
  personalAliases?: ReadonlySet<string>;
  toolLibraryLoading: boolean;
  toolLibraryError: string | null;
  toolBindingsLoading: boolean;
  toolBindingsError: string | null;
  toolBindingsSaving: boolean;
  sortedToolBindings: BotToolBindingRow[];
  toolBindingLabel: (binding: BotToolBindingRow) => string;
  toolBindingText: (binding: BotToolBindingRow) => string;
  toolBindingIsOutlet: (binding: BotToolBindingRow) => boolean;
  toolBindingIsOnline: (binding: BotToolBindingRow) => boolean;
  addToolBindings: (tools: ToolInstanceOption[]) => void;
}>();

const emit = defineEmits<{
  (e: 'load-tool-library'): void;
  (e: 'open-tool-editor', toolInstanceId: number): void;
  (e: 'move-tool-binding', bindingId: number, delta: number): void;
  (e: 'remove-tool-binding', bindingId: number): void;
  (e: 'toggle-tool-binding', bindingId: number, enabled: boolean): void;
}>();

const toolBindingPickerOpen = ref(false);
const newToolInstanceIds = ref<number[]>([]);
const displayToolBindings = computed(() => {
  const marked = markShadowedToolBindings(
    props.sortedToolBindings,
    'Another enabled bot tool with this alias has priority.'
  );

  return marked.map((binding) => binding.enabled && props.personalAliases?.has(binding.alias)
    ? { ...binding, shadowed: true, shadowedReason: 'Your personal tool has priority for this alias.' }
    : binding);
});
const linkedToolInstanceIds = computed(() => props.sortedToolBindings.map((binding) => binding.tool_instance_id));

function resetPicker() {
  toolBindingPickerOpen.value = false;
  newToolInstanceIds.value = [];
}

watch(
  () => props.resetKey,
  () => resetPicker()
);

function openToolBindingPicker() {
  if (props.sharedReadonly) return;
  if (!props.toolLibrary.length && !props.toolLibraryLoading) emit('load-tool-library');
  toolBindingPickerOpen.value = true;
}

function confirmToolBindings(toolInstanceIds: number[]) {
  const ids = Array.from(new Set((toolInstanceIds || []).map((id) => Number(id || 0)).filter(Boolean)));
  if (!ids.length) return;

  const available = props.selectableTools ?? props.toolLibrary;
  props.addToolBindings(ids.flatMap((id) => available.find((tool) => tool.id === id) ?? []));
  resetPicker();
}

function toolBindingType(binding: BotToolBindingRow) {
  return props.toolLibrary.find((tool) => tool.id === binding.tool_instance_id)?.type || '';
}

defineExpose({
  resetPicker,
});
</script>
