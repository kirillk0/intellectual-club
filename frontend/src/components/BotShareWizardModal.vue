<template>
  <ModalWindow
    :open="open"
    max-width="760px"
    :aria-label="title"
    :cancel-disabled="saving"
    :submit-disabled="!canSave"
    submit-shortcut="auto"
    @cancel="emit('update:open', false)"
    @submit="save"
  >
    <h3 style="margin: 0 0 12px">{{ title }}</h3>
    <div class="tabs" style="margin-bottom: 12px">
      <button class="tab" :class="{ active: tab === 'groups' }" type="button" @click="tab = 'groups'">Groups ({{ selected.length }})</button>
      <button class="tab" :class="{ active: tab === 'tools' }" type="button" @click="tab = 'tools'">Tools ({{ tools.length }})</button>
      <button class="tab" :class="{ active: tab === 'blocks' }" type="button" @click="tab = 'blocks'">Blocks ({{ blocks.length }})</button>
    </div>

    <div v-if="tab === 'groups'">
      <p class="muted">Select groups that should have access. Group members will see this bot read-only.</p>
      <div class="stack share-list">
        <p v-if="!groups.length" class="muted">You are not a member of any groups.</p>
        <label v-for="group in groups" :key="group.id" class="flex" style="gap: 10px; align-items: center">
          <input v-model="selected" type="checkbox" :value="group.id" :disabled="saving" />
          <span data-i18n-ignore>{{ group.name }}</span>
        </label>
      </div>
    </div>
    <div v-else>
      <p class="muted">Members can enable shared items in their chats even if they are off by default.</p>
      <p v-if="hasUnsavedBindings" class="muted">Only saved bindings are shown. Save the bot to update this list.</p>
      <div class="stack share-list">
        <p v-if="!rows.length" class="muted">{{ tab === 'tools' ? 'No tools attached.' : 'No blocks linked yet.' }}</p>
        <label v-for="item in rows" :key="`${tab}-${item.id}`" class="row share-binding">
          <span>
            <strong v-if="item.name" data-i18n-ignore>{{ item.alias ? `${item.name} (${item.alias})` : item.name }}</strong>
            <span v-else class="muted">Binding details unavailable. Reopen sharing settings to refresh.</span>
            <span v-if="item.enabled === false" class="muted"> · <span>Off by default</span></span>
          </span>
          <span class="flex" style="gap: 8px; align-items: center">
            <input v-model="flags[item.id]" type="checkbox" :disabled="saving || (!item.name && !flags[item.id])" />
            <span>Share with bot</span>
          </span>
        </label>
      </div>
    </div>

    <label v-if="needsConfirmation" class="card flex" style="gap: 8px; align-items: flex-start; margin-top: 12px">
      <input v-model="confirmed" type="checkbox" :disabled="saving" />
      <span>I understand that members can read shared blocks and their files and use shared tools, credentials and attached secrets.</span>
    </label>
    <div class="modal-actions">
      <button class="primary" type="button" :disabled="!canSave" @click="save">{{ saving ? 'Saving…' : 'Save' }}</button>
      <button type="button" :disabled="saving" @click="emit('update:open', false)">Cancel</button>
    </div>
  </ModalWindow>
</template>

<script setup lang="ts">
import { computed, ref, watch } from 'vue';
import ModalWindow from '@/components/ModalWindow.vue';
import type { Group } from '@/types/api';

export type BotShareChanges = {
  group_ids?: number[];
  expected_group_ids?: number[];
  tool_sharing: Record<string, boolean>;
  block_sharing: Record<string, boolean>;
};
type ShareBindingOption = { id: number; name: string | null; alias: string | null; enabled: boolean };
export type BotShareState = {
  group_ids: number[];
  tool_sharing: Record<string, boolean>;
  block_sharing: Record<string, boolean>;
  tool_bindings: ShareBindingOption[];
  block_bindings: ShareBindingOption[];
};

const props = withDefaults(defineProps<{
  open: boolean;
  title?: string;
  groups: Group[];
  initial: BotShareState;
  hasUnsavedBindings: boolean;
  saving?: boolean;
}>(), { title: 'Share bot', saving: false });

const emit = defineEmits<{
  (e: 'save', payload: BotShareChanges): void;
  (e: 'update:open', value: boolean): void;
}>();

// Each opening mounts a new modal with an owner-authorized, persisted snapshot.
const tab = ref<'groups' | 'tools' | 'blocks'>('groups');
const selected = ref([...props.initial.group_ids]);
const toolSharing = ref({ ...props.initial.tool_sharing });
const blockSharing = ref({ ...props.initial.block_sharing });
const confirmed = ref(false);
const initialGroups = new Set(props.initial.group_ids);
const addedGroup = computed(() => selected.value.some((id) => !initialGroups.has(id)));
const groupsChanged = computed(() => addedGroup.value || selected.value.length !== initialGroups.size);
// Authorize publication even if the set of groups changes in another window.
const needsConfirmation = computed(() => {
  if (addedGroup.value) return true;
  const sharedWithMembers = (current: Record<string, boolean>, initial: Record<string, boolean>) =>
    Object.entries(current).some(([id, shared]) => shared && (selected.value.length > 0 || !initial[id]));
  return sharedWithMembers(toolSharing.value, props.initial.tool_sharing) ||
    sharedWithMembers(blockSharing.value, props.initial.block_sharing);
});
const canSave = computed(() => !props.saving && (!needsConfirmation.value || confirmed.value));
watch([selected, toolSharing, blockSharing], () => { confirmed.value = false; }, { deep: true });

const tools = computed(() => props.initial.tool_bindings ?? []);
const blocks = computed(() => props.initial.block_bindings ?? []);
const rows = computed(() => tab.value === 'tools' ? tools.value : blocks.value);
const flags = computed(() => tab.value === 'tools' ? toolSharing.value : blockSharing.value);
function changedFlags(initial: Record<string, boolean>, draft: Record<string, boolean>) {
  return Object.fromEntries(Object.entries(draft).filter(([id, shared]) => shared !== initial[id]));
}
function save() {
  if (!canSave.value) return;
  emit('save', {
    ...(groupsChanged.value ? { group_ids: [...selected.value], expected_group_ids: [...initialGroups] } : {}),
    tool_sharing: changedFlags(props.initial.tool_sharing, toolSharing.value),
    block_sharing: changedFlags(props.initial.block_sharing, blockSharing.value),
  });
}
</script>

<style scoped>
.share-list { max-height: 45vh; gap: 10px; overflow: auto; }
.share-binding { justify-content: space-between; align-items: center; gap: 8px; }
</style>
