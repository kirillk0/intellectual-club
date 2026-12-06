<template>
  <section class="sidebar" :class="{ overlay: isMobile, 'align-right': isMobile }">
    <div class="panel-header">
      <h3 style="margin: 0">Library</h3>
      <button
        class="panel-toggle"
        type="button"
        @click="emit('update:rightOpen', false)"
        aria-label="Hide library"
      >
        <SvgIcon name="chevron-right" />
      </button>
      <div v-if="!readonly && chatTabDirty" class="toolbar-actions-right">
        <button
          class="icon-button primary"
          type="button"
          :title="saveLabel"
          :aria-label="saveLabel"
          :aria-busy="savingChatChanges"
          :disabled="savingChatChanges"
          @click="emit('save-chat-changes')"
        >
          <span v-if="savingChatChanges" class="crud-button-spinner" aria-hidden="true"></span>
          <SvgIcon v-else name="save" size="16" />
        </button>
        <button
          class="icon-button"
          type="button"
          :title="cancelLabel"
          :aria-label="cancelLabel"
          :disabled="savingChatChanges"
          @click="emit('cancel-chat-changes')"
        >
          <SvgIcon name="undo" size="16" />
        </button>
      </div>
    </div>

    <div class="stack panel-body" style="gap: 14px">
      <div class="panel-pane chat-library-pane">
        <div class="panel-section">
          <KnowledgeBlockLinksCard
            :title="translate('Chat blocks')"
            :show-header-actions="!readonly"
            :items="chatBlocks"
            :blockName="chatBlockName"
            :blockImage="chatBlockImage"
            :blockVersion="chatBlockVersion"
            :blockTokenCount="chatBlockTokenCount"
            :metaText="chatBlockMeta"
            :openable="true"
            :readonly="readonly"
            :show-toggle="!readonly"
            :show-actions="!readonly"
            :addDisabled="readonly || savingChatChanges"
            :newDisabled="readonly || savingChatChanges"
            @add="emit('open-chat-blocks-picker')"
            @new="emit('open-new-block')"
            @open="(blockId) => emit('open-chat-block-editor', blockId)"
            @move="(block, delta) => emit('move-chat-block', block, delta)"
            @remove="(id) => emit('remove-chat-block', id)"
            @toggle="(block, enabled) => emit('set-chat-block-enabled', block.id, enabled)"
          />
        </div>

        <div class="panel-section">
          <ToolBindingsCard
            :title="translate('Chat tools')"
            :show-header-actions="!readonly"
            :items="chatToolBindings"
            :toolLabel="toolBindingLabel"
            :toolText="toolBindingText"
            :toolType="toolBindingType"
            :toolIsOutlet="toolBindingIsOutlet"
            :toolIsOnline="toolBindingIsOnline"
            emptyText="No tools linked."
            toggleLabel="enabled"
            :readonly="readonly"
            :show-toggle="!readonly"
            :show-actions="!readonly"
            :openable="true"
            :addDisabled="readonly || savingChatChanges || !toolLibrary.length"
            @add="openToolBindingPicker"
            @open="(toolInstanceId) => emit('open-chat-tool-editor', toolInstanceId)"
            :toggleDisabled="() => readonly || savingChatChanges"
            :actionsDisabled="() => readonly || savingChatChanges"
            @toggle="(binding, enabled) => emit('set-chat-tool-binding-enabled', binding.id, enabled)"
            @move="(binding, delta) => emit('move-chat-tool-binding', binding, delta)"
            @remove="(id) => emit('remove-chat-tool-binding', id)"
          >
            <template #note>
              <p v-if="!readonly && !toolLibrary.length" class="muted" style="margin: 0">No editable tools available.</p>
            </template>
          </ToolBindingsCard>
        </div>

        <div class="panel-section">
          <KnowledgeBlockLinksCard
            :title="translate('Blocks from bot')"
            :items="botBlocks"
            :toggle-marker="bindingMarker"
            :item-key="(item) => `${item.kind}:${item.binding_id}`"
            :block-name="(_id, item) => item.name"
            :block-image="chatBlockImage"
            :block-version="chatBlockVersion"
            :block-token-count="chatBlockTokenCount"
            :show-header-actions="false"
            :show-actions="false"
            :show-toggle="!readonly"
            :readonly="readonly || savingChatChanges"
            openable
            @open="(id) => emit('open-chat-block-editor', id, botBlocks.map((row) => row.block))"
            @toggle="setOverride"
          >
            <template #item-meta-extra="{ item }">
              <span v-if="readonly || personal(item)" class="muted binding-origin">{{ bindingMeta(item) }}</span>
            </template>
            <template v-if="!readonly" #item-actions="{ item }">
              <button v-if="item.override_enabled !== null" class="binding-reset" type="button"
                :title="resetLabel(item)" :aria-label="resetLabel(item)" :disabled="savingChatChanges"
                @click="setOverride(item, null)">
                <SvgIcon name="undo" size="15" />
              </button>
            </template>
          </KnowledgeBlockLinksCard>
        </div>

        <div class="panel-section">
          <ToolBindingsCard
            :title="translate('Tools from bot')"
            :items="botTools"
            :toggle-marker="bindingMarker"
            :tool-label="(item) => item.name"
            :tool-text="(item) => toolBindingDisplayText(item.tool)"
            :tool-type="(item) => item.tool.type"
            :tool-is-outlet="(item) => item.tool.type === 'outlet'"
            :tool-is-online="(item) => Boolean(item.tool.outlet_online)"
            :show-header-actions="false"
            :show-actions="false"
            :show-toggle="!readonly"
            :readonly="readonly || savingChatChanges"
            empty-text="No tools linked."
            openable
            @open="(id) => emit('open-chat-tool-editor', id, botTools.map((row) => row.tool_instance_id))"
            @toggle="setOverride"
          >
            <template #item-meta-extra="{ item }">
              <span v-if="readonly || personal(item)" class="muted binding-origin">{{ bindingMeta(item) }}</span>
            </template>
            <template v-if="!readonly" #item-actions="{ item }">
              <button v-if="item.override_enabled !== null" class="binding-reset" type="button"
                :title="resetLabel(item)" :aria-label="resetLabel(item)" :disabled="savingChatChanges"
                @click="setOverride(item, null)">
                <SvgIcon name="undo" size="15" />
              </button>
            </template>
          </ToolBindingsCard>
        </div>

      </div>
    </div>

    <ToolBindingPickerModal
      v-if="!readonly"
      v-model:open="toolBindingPickerOpen"
      :selected="newChatToolInstanceIds"
      title="Add chat tool"
      :tools="toolLibrary"
      :disabledToolIds="linkedToolInstanceIds"
      :saving="readonly || savingChatChanges"
      @update:selected="(value) => emit('update:newChatToolInstanceIds', value)"
      @confirm="confirmToolBindings"
    />
  </section>
</template>

<script setup lang="ts">
import { computed, ref } from 'vue';
import { translate } from '@/i18n';
import type { ChatBindingOption, ChatBindingOverride } from '@/features/chat/types';
import SvgIcon from '@/components/icons/SvgIcon.vue';
import KnowledgeBlockLinksCard from '@/components/KnowledgeBlockLinksCard.vue';
import ToolBindingsCard from '@/components/ToolBindingsCard.vue';
import ToolBindingPickerModal from '@/components/ToolBindingPickerModal.vue';
import { toolBindingDisplayText } from '@/features/tools/model/toolInstances';
import type { ImageAsset, ToolInstanceOption } from '@/types/api';

type ChatBlockLink = {
  id: number;
  block: number;
  enabled: boolean;
  sequence: number;
};

type ChatToolBindingLink = {
  id: number;
  alias: string;
  enabled: boolean;
  sequence: number;
  tool_instance_id: number;
};

interface Props {
  isMobile: boolean;
  chatTabDirty: boolean;
  savingChatChanges: boolean;
  readonly?: boolean;
  bindingOptions: ChatBindingOption[];
  chatBlocks: ChatBlockLink[];
  chatToolBindings: ChatToolBindingLink[];
  toolLibrary: ToolInstanceOption[];
  newChatToolInstanceIds: number[];
  chatBlockName: (blockId: number) => string;
  chatBlockImage: (blockId: number) => ImageAsset | null;
  chatBlockVersion: (blockId: number) => string | undefined;
  chatBlockTokenCount: (blockId: number) => number | null | undefined;
  chatBlockMeta: (block: ChatBlockLink) => string;
  toolLabel: (toolInstanceId: number) => string;
  toolIsOutlet: (toolInstanceId: number) => boolean;
  toolIsOnline: (toolInstanceId: number) => boolean;
}

const props = withDefaults(defineProps<Props>(), {
  readonly: false,
});
const toolBindingPickerOpen = ref(false);
const saveLabel = computed(() => translate(props.savingChatChanges ? 'Saving…' : 'Save'));
const cancelLabel = computed(() => translate('Cancel'));

const emit = defineEmits<{
  (e: 'update:rightOpen', value: boolean): void;
  (e: 'save-chat-changes'): void;
  (e: 'cancel-chat-changes'): void;
  (e: 'open-chat-blocks-picker'): void;
  (e: 'open-new-block'): void;
  (e: 'open-chat-block-editor', blockId: number, recordsetIds?: number[]): void;
  (e: 'move-chat-block', block: ChatBlockLink, delta: number): void;
  (e: 'remove-chat-block', blockId: number): void;
  (e: 'set-binding-override', write: ChatBindingOverride): void;
  (e: 'set-chat-block-enabled', blockId: number, enabled: boolean): void;
  (e: 'update:newChatToolInstanceIds', value: number[]): void;
  (e: 'add-chat-tool-binding', value: number[]): void;
  (e: 'open-chat-tool-editor', toolInstanceId: number, recordsetIds?: number[]): void;
  (e: 'move-chat-tool-binding', binding: ChatToolBindingLink, delta: number): void;
  (e: 'remove-chat-tool-binding', bindingId: number): void;
  (e: 'set-chat-tool-binding-enabled', bindingId: number, enabled: boolean): void;
}>();

// The server returns bot bindings first, then personal additions in their own order.
// Use this display order rather than interleaving their independent sequence numbers.
const botBlocks = computed(() => props.bindingOptions.flatMap((row, sequence) =>
  row.kind === 'bot_block' || row.kind === 'personal_block'
    ? [{ ...row, id: row.binding_id, block: row.target.id, enabled: row.effective_enabled, sequence }]
    : []
));
const botTools = computed(() => props.bindingOptions.flatMap((row, sequence) => {
  if (!('type' in row.target)) return [];
  const alias = row.alias || '';
  return [{
    ...row, id: row.binding_id, source: row.kind, tool_instance_id: row.target.id,
    tool: { ...row.target, name: row.name, alias }, alias, sequence, enabled: row.effective_enabled,
    shadowed: row.shadowed && row.effective_enabled,
    shadowedReason: translate('Another tool with this alias takes priority in the saved chat.'),
  }];
}));
const personal = (row: ChatBindingOption) => row.kind === 'personal_block' || row.kind === 'personal_tool';
const bindingMarker = (row: ChatBindingOption) => row.effective_enabled !== row.base_enabled
  ? translate(personal(row) ? 'Differs from my default' : 'Differs from bot default')
  : undefined;
const bindingMeta = (row: ChatBindingOption) => {
  return [personal(row) && translate('Personal addition'),
    props.readonly && row.override_enabled !== null && translate('Set in this chat'),
    props.readonly && translate(row.effective_enabled ? 'Enabled' : 'Disabled')].filter(Boolean).join(' · ');
};
const resetLabel = (row: ChatBindingOption) => translate(personal(row) ? 'Use my default' : 'Use bot default');
const setOverride = ({ kind, binding_id }: ChatBindingOption, enabled: boolean | null) => {
  if (!props.readonly && !props.savingChatChanges) emit('set-binding-override', { kind, binding_id, enabled });
};

const openToolBindingPicker = () => {
  if (props.readonly) return;
  toolBindingPickerOpen.value = true;
};

const linkedToolInstanceIds = computed(() => props.chatToolBindings.map((binding) => binding.tool_instance_id));

const confirmToolBindings = (toolInstanceIds: number[]) => {
  if (props.readonly) return;
  emit('add-chat-tool-binding', toolInstanceIds);
};

const toolBindingLabel = (binding: ChatToolBindingLink) => props.toolLabel(binding.tool_instance_id);
const toolBindingText = (binding: ChatToolBindingLink) => {
  const tool = props.toolLibrary.find((item) => item.id === binding.tool_instance_id);
  return toolBindingDisplayText(tool, binding.alias, `Tool #${binding.tool_instance_id}`);
};
const toolBindingType = (binding: ChatToolBindingLink) =>
  props.toolLibrary.find((item) => item.id === binding.tool_instance_id)?.type || '';
const toolBindingIsOutlet = (binding: ChatToolBindingLink) => props.toolIsOutlet(binding.tool_instance_id);
const toolBindingIsOnline = (binding: ChatToolBindingLink) => props.toolIsOnline(binding.tool_instance_id);
</script>

<style scoped>
.chat-library-pane {
  display: flex;
  flex-direction: column;
}

.chat-library-pane .panel-section + .panel-section {
  padding-top: 12px;
  border-top: 1px solid rgba(148, 163, 184, 0.28);
}
.binding-origin {
  display: block;
  margin-top: 2px;
  font-size: 0.9rem;
}
.binding-reset {
  display: inline-grid;
  place-items: center;
  width: 28px;
  height: 28px;
  padding: 0;
}
</style>
