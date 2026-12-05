<template>
  <div class="stack">
    <CrudHeader
      title="Bot"
      :dirty="headerDirty"
      :position="positionNumber"
      :total="totalCount"
      :navDisabled="navDisabled"
      :showDelete="!isNew && !sharedReadonly"
      :showDuplicate="!isNew"
      :loading="loading"
      :loadError="Boolean(loadError)"
      :saving="saving"
      :duplicating="duplicating"
      :deleting="deleting"
      :duplicated="duplicated"
      @save="save"
      @cancel="cancelChanges"
      @close="goList"
      @create="createNew"
      @prev="goPrev"
      @next="goNext"
      @delete="remove"
      @duplicate="duplicate"
    >
      <template #extra-actions="{ disabled }">
        <ShareToolbarButton
          v-if="!isNew && !sharedReadonly"
          :shared="hasOutgoingShares"
          :disabled="disabled || shareOpening"
          @click="openShareModal"
        />
      </template>
    </CrudHeader>

    <p v-if="loadError" class="error-text">{{ loadError }}</p>
    <RemoteUpdateNotice
      v-if="remoteUpdateAvailable"
      @reload="reloadRemoteDocument"
      @keep-editing="keepEditingRemoteDocument"
    />
    <div v-if="sharedReadonly" class="card share-banner">
      <strong>Shared with you.</strong> This bot is read-only. Duplicate it to create an editable copy.
    </div>

    <fieldset class="stack" :disabled="loading || busy || Boolean(loadError)">
      <div class="card stack">
        <div v-if="formErrors.length" class="error-text">{{ formErrors.join(' ') }}</div>

        <label :class="{ 'field-error': errors.hasField('name') }">
          Name
          <input v-model="form.name" class="full" :disabled="sharedReadonly" @input="errors.clearField('name')" />
          <div v-if="errors.hasField('name')" class="error-text">{{ errors.messageFor('name') }}</div>
        </label>
      </div>

      <div class="card stack">
        <div class="tabs">
          <button class="tab" :class="{ active: botTab === 'blocks' }" type="button" @click="botTab = 'blocks'">
            Blocks ({{ blocksTabCount }})
          </button>
          <button class="tab" :class="{ active: botTab === 'tools' }" type="button" @click="botTab = 'tools'">
            Tools ({{ toolsTabCount }})
          </button>
          <button class="tab" :class="{ active: botTab === 'context' }" type="button" @click="botTab = 'context'">
            Settings
          </button>
          <button class="tab" :class="{ active: botTab === 'configTags' }" type="button" @click="botTab = 'configTags'">
            Config tags ({{ configTagsTabCount }})
          </button>
          <button
            class="tab"
            :class="{ active: botTab === 'firstMessages' }"
            type="button"
            @click="botTab = 'firstMessages'"
          >
            First messages ({{ firstMessagesTabCount }})
          </button>
        </div>

        <div v-if="botTab === 'blocks'" class="stack">
          <BotKnowledgeBlocksSection
            v-for="section in blockSections" :key="section.title"
            :title="section.title" :personal="section.personal"
            :resetKey="editor.idParam.value ?? 'new'"
            :items="section.items" :knowledgeBlocks="section.library"
            :linkedBlockIds="section.items.map((row) => row.block)"
            :bindingsLoaded="bindings.loaded.value" :bindingsLoading="bindings.loading.value" :bindingsError="section.error"
            :saving="saving" :isNew="isNew" :sharedReadonly="section.readonly"
            :blockName="blockName" :blockImage="blockImage" :blockVersion="blockVersion" :blockTokenCount="blockTokenCount"
            @add-blocks="section.add" @open-new-block="section.create" @open-block-editor="openBlockEditor"
            @move="section.move" @remove="section.remove" @set-enabled="section.toggle"
          />
        </div>

        <div v-else-if="botTab === 'tools'" class="stack">
          <BotToolsSection
            v-for="section in toolSections" :key="section.title"
            :title="section.title" :personal="section.personal"
            :isNew="isNew" :sharedReadonly="section.readonly" :resetKey="editor.idParam.value ?? 'new'"
            :toolLibrary="toolLibrary" :selectableTools="section.library" :personalAliases="section.personal ? undefined : personalAliases"
            :toolLibraryLoading="toolLibraryLoading" :toolLibraryError="toolLibraryError"
            :toolBindingsLoading="toolBindings.loading.value" :toolBindingsError="section.error" :toolBindingsSaving="saving"
            :sortedToolBindings="section.items" :toolBindingLabel="toolBindingLabel" :toolBindingText="toolBindingText"
            :toolBindingIsOutlet="toolBindingIsOutlet" :toolBindingIsOnline="toolBindingIsOnline" :addToolBindings="section.add"
            @load-tool-library="loadToolLibrary" @open-tool-editor="openToolEditor"
            @move-tool-binding="section.move" @remove-tool-binding="section.remove" @toggle-tool-binding="section.toggle"
          />
        </div>

        <div
          v-else-if="botTab === 'firstMessages'"
          :class="['stack', errors.hasField('first_messages') && 'field-error']"
        >
          <div v-if="errors.hasField('first_messages')" class="error-text">{{ errors.messageFor('first_messages') }}</div>
          <div class="flex" style="justify-content: space-between; align-items: center; gap: 10px">
            <strong>First messages</strong>
            <button type="button" @click="addFirstMessage" :disabled="saving || sharedReadonly">Add</button>
          </div>

          <div v-if="form.first_messages.length" class="stack" style="gap: 10px">
            <div
              v-for="(msg, idx) in form.first_messages"
              :key="`fm-${idx}`"
              class="row"
              style="align-items: flex-start"
            >
              <div style="flex: 1; min-width: 0">
                <textarea
                  v-model="form.first_messages[idx]"
                  class="full"
                  rows="3"
                  placeholder="Message"
                  :disabled="sharedReadonly"
                  @input="errors.clearField('first_messages')"
                ></textarea>
                <div class="muted" style="font-size: 0.85rem">Order {{ idx + 1 }}</div>
              </div>
              <div class="flex" style="gap: 8px; align-items: center">
                <button type="button" :disabled="sharedReadonly || idx === 0" @click="moveFirstMessage(idx, -1)">↑</button>
                <button
                  type="button"
                  :disabled="sharedReadonly || idx === form.first_messages.length - 1"
                  @click="moveFirstMessage(idx, 1)"
                >
                  ↓
                </button>
                <button type="button" :disabled="sharedReadonly" @click="removeFirstMessage(idx)">✕</button>
              </div>
            </div>
          </div>
          <p v-else class="muted">No first messages yet.</p>
        </div>

        <div v-else-if="botTab === 'context'" class="settings-sections">
          <section class="settings-section">
            <header class="settings-section__header">
              <h3 class="settings-section__title">Avatar</h3>
            </header>

            <div class="bot-avatar">
              <ImageThumbnail :image="form.image" :label="form.name" :size="56" />
              <div class="bot-avatar__info">
                <template v-if="form.image">
                  <div class="bot-avatar__filename" data-i18n-ignore>{{ form.image.filename }}</div>
                  <div class="settings-field__hint">
                    {{ form.image.mime_type }} · {{ formatBytes(form.image.size_bytes) }}
                  </div>
                </template>
                <div v-else class="muted">No image uploaded.</div>
                <div v-if="isNew" class="settings-field__hint">Save the bot before uploading an image.</div>
              </div>
              <div class="settings-actions">
                <button type="button" :disabled="isNew || saving || sharedReadonly" @click="triggerImageUpload">Upload</button>
                <button
                  type="button"
                  class="danger"
                  :disabled="!form.image || saving || sharedReadonly"
                  @click="removeImage"
                >
                  Remove
                </button>
              </div>
            </div>

            <input ref="imageInput" type="file" accept="image/*" style="display: none" @change="handleImageSelected" />
          </section>

          <section class="settings-section">
            <header class="settings-section__header">
              <h3 class="settings-section__title">Generation</h3>
            </header>

            <div class="settings-grid">
              <div class="settings-field" :class="{ 'field-error': errors.hasField('default_llm_configuration_id') }">
                <label class="settings-field__label" for="bot-default-llm-configuration">Default configuration</label>
                <select
                  id="bot-default-llm-configuration"
                  v-model="form.default_llm_configuration_id"
                  class="full"
                  :disabled="sharedReadonly || llmConfigurationsLoading"
                  @change="errors.clearField('default_llm_configuration_id')"
                >
                  <option :value="null">No default configuration</option>
                  <option v-for="cfg in llmConfigurationOptions" :key="cfg.id" :value="cfg.id">
                    {{ configurationOptionLabel(cfg) }}
                  </option>
                </select>
                <div v-if="llmConfigurationsLoading" class="settings-field__hint">Loading configurations…</div>
                <div v-else-if="llmConfigurationsError" class="error-text">{{ llmConfigurationsError }}</div>
                <div v-else class="settings-field__hint">
                  New chats start with the configuration of your latest chat with this bot, or with this one if there
                  is no such chat.
                </div>
                <div v-if="errors.hasField('default_llm_configuration_id')" class="error-text">
                  {{ errors.messageFor('default_llm_configuration_id') }}
                </div>
              </div>

              <div class="settings-field" :class="{ 'field-error': errors.hasField('history_mode') }">
                <label class="settings-field__label" for="bot-history-mode">History mode</label>
                <select
                  id="bot-history-mode"
                  v-model="form.history_mode"
                  class="full"
                  :disabled="sharedReadonly"
                  @change="errors.clearField('history_mode')"
                >
                  <option value="agent">Agent — dialogue and tools</option>
                  <option value="chat">Chat — visible dialogue</option>
                  <option value="full">Full — dialogue, tools and reasoning</option>
                </select>
                <div class="settings-field__hint">
                  Full reuses reasoning only from the same configuration. Chat keeps user messages, steering and
                  answers. Agent is the default.
                </div>
                <div v-if="errors.hasField('history_mode')" class="error-text">{{ errors.messageFor('history_mode') }}</div>
              </div>
            </div>
          </section>

          <section class="settings-section" :class="{ 'field-error': errors.hasField('handoff_message_block_id') }">
            <header class="settings-section__header">
              <h3 class="settings-section__title">Context compaction</h3>
              <p class="settings-section__description">
                Prompt the model uses to summarize context when compacting it in the current chat.
              </p>
            </header>

            <div class="bot-handoff">
              <div v-if="selectedHandoffBlock" class="list bot-handoff__block">
                <KnowledgeBlockListItem
                  :name="selectedHandoffBlock.name"
                  :image="selectedHandoffBlock.image"
                  :version="selectedHandoffBlock.version"
                  :tokenCount="selectedHandoffBlock.token_count"
                  :bodyHref="`/catalogs/knowledge-blocks/${selectedHandoffBlock.id}`"
                  @open="openBlockEditor(selectedHandoffBlock.id)"
                />
              </div>
              <div v-else class="bot-handoff__block muted">Use default compaction prompt</div>
              <div class="settings-actions">
                <button type="button" :disabled="sharedReadonly" @click="openHandoffBlockPicker">
                  {{ form.handoff_message_block_id ? 'Change' : 'Select' }}
                </button>
                <button
                  type="button"
                  :disabled="sharedReadonly || !form.handoff_message_block_id"
                  @click="clearHandoffMessageBlock"
                >
                  Clear
                </button>
              </div>
            </div>
            <div class="settings-field__hint">Only the block content is used as the prompt. The title is ignored.</div>

            <div v-if="errors.hasField('handoff_message_block_id')" class="error-text">
              {{ errors.messageFor('handoff_message_block_id') }}
            </div>
          </section>

          <section class="settings-section">
            <header class="settings-section__header">
              <h3 class="settings-section__title">Limits</h3>
            </header>

            <div class="settings-grid settings-grid--compact">
              <div class="settings-field" :class="{ 'field-error': errors.hasField('max_tool_rounds') }">
                <label class="settings-field__label" for="bot-max-tool-rounds">Max tool rounds</label>
                <input
                  id="bot-max-tool-rounds"
                  v-model.number="form.max_tool_rounds"
                  type="number"
                  min="0"
                  class="full"
                  :disabled="sharedReadonly"
                  @input="errors.clearField('max_tool_rounds')"
                />
                <div class="settings-field__hint">Tool call rounds allowed in one response.</div>
                <div v-if="errors.hasField('max_tool_rounds')" class="error-text">
                  {{ errors.messageFor('max_tool_rounds') }}
                </div>
              </div>

              <div class="settings-field" :class="{ 'field-error': errors.hasField('context_soft_limit_percent') }">
                <label class="settings-field__label" for="bot-context-soft-limit">Context soft limit (%)</label>
                <input
                  id="bot-context-soft-limit"
                  v-model.number="form.context_soft_limit_percent"
                  type="number"
                  min="1"
                  max="100"
                  class="full"
                  :disabled="sharedReadonly"
                  @input="errors.clearField('context_soft_limit_percent')"
                />
                <div class="settings-field__hint">Above this share of the context window, tool calls are refused.</div>
                <div v-if="errors.hasField('context_soft_limit_percent')" class="error-text">
                  {{ errors.messageFor('context_soft_limit_percent') }}
                </div>
              </div>

              <div class="settings-field" :class="{ 'field-error': errors.hasField('max_file_size_bytes') }">
                <label class="settings-field__label" for="bot-max-file-size">Max file size (MB)</label>
                <input
                  id="bot-max-file-size"
                  v-model.number="form.max_file_size_mb"
                  type="number"
                  min="1"
                  class="full"
                  :disabled="sharedReadonly"
                  @input="errors.clearField('max_file_size_bytes')"
                />
                <div class="settings-field__hint">Applies to each file uploaded to a chat.</div>
                <div v-if="errors.hasField('max_file_size_bytes')" class="error-text">
                  {{ errors.messageFor('max_file_size_bytes') }}
                </div>
              </div>
            </div>
          </section>
        </div>

        <div v-else-if="botTab === 'configTags'" class="stack">
          <div class="flex" style="justify-content: space-between; align-items: center; gap: 10px">
            <strong>Compatible configuration tags</strong>
            <button
              type="button"
              @click="compatibleTagsPickerOpen = true"
              :disabled="saving || configurationTagsLoading || sharedReadonly"
            >
              Add tags
            </button>
          </div>

          <div class="muted">
            If the list is empty, chats with this bot will not filter the configuration selector.
          </div>

          <p v-if="configurationTagsLoading" class="muted">Loading…</p>
          <p v-else-if="configurationTagsError" class="error-text">{{ configurationTagsError }}</p>

          <div v-else-if="attachedCompatibleTags.length" class="list">
            <div v-for="tag in attachedCompatibleTags" :key="tag.id" class="row" style="align-items: center; gap: 8px">
              <div style="font-weight: 600; min-width: 0; overflow: hidden; text-overflow: ellipsis">
                {{ tag.name }}
              </div>
              <button type="button" :disabled="saving || sharedReadonly" @click="removeCompatibleTag(tag.id)">Remove</button>
            </div>
          </div>
          <p v-else class="muted">No compatible tags selected.</p>

          <p v-if="compatibleTagBindingsLoading" class="muted">Loading bindings…</p>
          <p v-else-if="compatibleTagBindingsError" class="error-text">{{ compatibleTagBindingsError }}</p>
          <p v-if="compatibleTagBindingsDirty" class="muted">Tag changes will be saved when you save the bot.</p>
        </div>
      </div>
    </fieldset>

    <LlmConfigurationTagsPickerModal
      v-model:open="compatibleTagsPickerOpen"
      title="Select compatible tags"
      :tags="allConfigurationTags"
      :selectedTagIds="draftCompatibleTagIds"
      :loading="configurationTagsLoading"
      :error="configurationTagsError"
      @toggle="toggleCompatibleTag"
    />

    <KnowledgeBlocksPickerModal
      v-model:open="handoffBlockPickerOpen"
      v-model:selected="handoffBlockPickerSelected"
      title="Select compaction summary block"
      :blocks="knowledgeBlocks"
      selectionMode="single"
      confirmLabel="Select"
      @confirm="setHandoffMessageBlock"
    />

    <BotShareWizardModal
      v-if="shareModalOpen && shareState"
      v-model:open="shareModalOpen"
      :groups="shareGroups" :initial="shareState"
      :hasUnsavedBindings="bindings.dirty.value || toolBindings.dirty.value"
      :saving="shareSaving" @save="saveSharing"
    />
  </div>

</template>

<script setup lang="ts">
import { computed, ref, watch } from 'vue';
import { useQuery } from '@tanstack/vue-query';
import { useRoute } from 'vue-router';
import { api, getApiErrorMessage } from '@/api/client';
import BotShareWizardModal, { type BotShareState, type BotShareChanges } from '@/components/BotShareWizardModal.vue';
import CrudHeader from '@/components/CrudHeader.vue';
import RemoteUpdateNotice from '@/components/RemoteUpdateNotice.vue';
import ShareToolbarButton from '@/components/ShareToolbarButton.vue';
import KnowledgeBlockListItem from '@/components/KnowledgeBlockListItem.vue';
import KnowledgeBlocksPickerModal from '@/components/KnowledgeBlocksPickerModal.vue';
import ImageThumbnail from '@/components/ImageThumbnail.vue';
import LlmConfigurationTagsPickerModal from '@/components/LlmConfigurationTagsPickerModal.vue';
import { deleteBotImage, uploadBotImage } from '@/api/images';
import BotKnowledgeBlocksSection from '@/features/catalogs/components/BotKnowledgeBlocksSection.vue';
import BotToolsSection from '@/features/catalogs/components/BotToolsSection.vue';
import { useCrudEditor } from '@/features/catalogs/model/useCrudEditor';
import { useEditorTabState } from '@/features/catalogs/model/useEditorUiState';
import {
  useKnowledgeBlockBindingsDraft,
  type KnowledgeBlockLinkItem,
} from '@/features/catalogs/model/useKnowledgeBlockBindingsDraft';
import { useKnowledgeBlockNewDraft } from '@/features/catalogs/model/useKnowledgeBlockNewDraft';
import {
  parseBotToolBindingRow,
  useBotToolBindings,
  type BotToolBindingRow,
} from '@/features/catalogs/model/useBotToolBindings';
import { usePersonalBotBindings } from '@/features/catalogs/model/usePersonalBotBindings';
import { useUnsavedChangesGuard } from '@/features/catalogs/model/useUnsavedChangesGuard';
import { createRecordset } from '@/features/catalogs/model/recordsets';
import { parseImageAsset } from '@/features/media/image';
import { serverStateKeys, serverStateQueryClient } from '@/features/serverState/queryClient';
import { useStackNavigation } from '@/features/stack/useStackNavigation';
import {
  mergeToolInstanceOptions,
  parseToolInstanceOption,
  useToolInstanceLibrary,
} from '@/features/tools/model/toolInstances';
import {
  createJsonApiIncludedIndex,
  jsonApiList,
  relatedResource,
  relatedResources,
  relationshipId,
  toIntId,
  type JsonApiResource,
  type JsonApiSingleResponse,
} from '@/api/jsonApi';
import type { Group, HistoryMode, ImageAsset, KnowledgeBlock, ToolInstanceOption } from '@/types/api';

type BotForm = {
  name: string;
  history_mode: HistoryMode;
  image: ImageAsset | null;
  first_messages: string[];
  default_llm_configuration_id: number | null;
  handoff_message_block_id: number | null;
  max_tool_rounds: number;
  context_soft_limit_percent: number;
  max_file_size_mb: number;
  can_edit: boolean;
  shared_incoming: boolean;
  shared_outgoing: boolean;
};

type ConfigurationTagRow = { id: number; name: string };
type CompatibleTagBindingRow = { id: number; llm_configuration_tag_id: number; tag_name: string };
type LlmConfigurationOption = { id: number; model_name: string; note: string; enabled: boolean };

const route = useRoute();
const stackNav = useStackNavigation();

const BOT_DOCUMENT_INCLUDE = [
  'default_llm_configuration',
  'knowledge_block_bindings.knowledge_block',
  'handoff_message_block',
  'compatible_configuration_tag_bindings.llm_configuration_tag',
  'tool_bindings.tool_instance',
  'user_tool_bindings.tool_instance',
  'user_knowledge_block_bindings.knowledge_block',
].join(',');

function normalizeTagIds(ids: number[]) {
  return Array.from(new Set((ids || []).filter((id): id is number => typeof id === 'number' && id > 0))).sort(
    (a, b) => a - b
  );
}

function fromApi(resource: JsonApiResource): Partial<BotForm> {
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const rawFirst = Array.isArray(attrs.first_messages) ? (attrs.first_messages as unknown[]) : [];
  const first_messages = rawFirst.map((m) => String(m || '')).filter((m) => m.trim() !== '');
  return {
    name: String(attrs.name || ''),
    history_mode: attrs.history_mode === 'chat' || attrs.history_mode === 'full' ? attrs.history_mode : 'agent',
    image: parseImageAsset(attrs.image),
    first_messages,
    default_llm_configuration_id:
      typeof attrs.default_llm_configuration_id === 'number'
        ? attrs.default_llm_configuration_id
        : (toIntId(attrs.default_llm_configuration_id as any) ?? relationshipId(resource, 'default_llm_configuration')),
    handoff_message_block_id:
      typeof attrs.handoff_message_block_id === 'number'
        ? attrs.handoff_message_block_id
        : (toIntId(attrs.handoff_message_block_id as any) ?? relationshipId(resource, 'handoff_message_block')),
    max_tool_rounds:
      typeof attrs.max_tool_rounds === 'number' ? attrs.max_tool_rounds : Number(attrs.max_tool_rounds || 300),
    context_soft_limit_percent:
      typeof attrs.context_soft_limit_percent === 'number'
        ? attrs.context_soft_limit_percent
        : Number(attrs.context_soft_limit_percent || 80),
    max_file_size_mb:
      typeof attrs.max_file_size_bytes === 'number'
        ? Math.max(1, Math.round(attrs.max_file_size_bytes / (1024 * 1024)))
        : 500,
    can_edit: attrs.can_edit !== false,
    shared_incoming: Boolean(attrs.shared_incoming),
    shared_outgoing: Boolean(attrs.shared_outgoing),
  };
}

function botDocumentQuery() {
  const qs = new URLSearchParams();
  qs.set('include', BOT_DOCUMENT_INCLUDE);
  return qs;
}

function parseConfigurationTagRow(resource: JsonApiResource | null | undefined): ConfigurationTagRow | null {
  if (!resource) return null;
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  return { id, name: String(attrs.name || '').trim() };
}

function parseKnowledgeBlockOption(resource: JsonApiResource | null | undefined): KnowledgeBlock | null {
  if (!resource) return null;
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  return {
    id,
    name: String(attrs.name || ''),
    can_edit: attrs.can_edit === true,
    image: parseImageAsset(attrs.image),
    version: typeof attrs.version === 'string' ? attrs.version : null,
    token_count: typeof attrs.token_count === 'number' ? attrs.token_count : toIntId(attrs.token_count as any),
  } satisfies KnowledgeBlock;
}

function parseKnowledgeBlockBindingItem(
  resource: JsonApiResource,
  includedIndex: ReturnType<typeof createJsonApiIncludedIndex>
): KnowledgeBlockLinkItem | null {
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const blockId =
    parseKnowledgeBlockOption(relatedResource(resource, 'knowledge_block', includedIndex))?.id ??
    relationshipId(resource, 'knowledge_block') ??
    toIntId(attrs.knowledge_block_id as any);

  if (!blockId) return null;

  return {
    id,
    block: blockId,
    enabled: Boolean(attrs.enabled),
    sequence: typeof attrs.sequence === 'number' ? attrs.sequence : Number(attrs.sequence || 0),
  };
}

function parseCompatibleTagBindingRow(
  resource: JsonApiResource,
  includedIndex: ReturnType<typeof createJsonApiIncludedIndex>
): CompatibleTagBindingRow | null {
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const tagId =
    relationshipId(resource, 'llm_configuration_tag') ??
    (typeof attrs.llm_configuration_tag_id === 'number'
      ? attrs.llm_configuration_tag_id
      : toIntId(attrs.llm_configuration_tag_id as any));

  if (!tagId) return null;

  return {
    id,
    llm_configuration_tag_id: tagId,
    tag_name:
      parseConfigurationTagRow(relatedResource(resource, 'llm_configuration_tag', includedIndex))?.name ??
      String(attrs.tag_name || '').trim(),
  };
}

const editor = useCrudEditor<BotForm>({
  type: 'bots',
  basePath: '/api/ash/bots',
  indexPath: '/catalogs/bots',
  editPath: (id) => `/catalogs/bots/${id}`,
  defaultForm: () => ({
    name: '',
    history_mode: 'agent',
    image: null,
    first_messages: [],
    default_llm_configuration_id: null,
    handoff_message_block_id: null,
    max_tool_rounds: 300,
    context_soft_limit_percent: 80,
    max_file_size_mb: 500,
    can_edit: true,
    shared_incoming: false,
    shared_outgoing: false,
  }),
  fromApi,
  toAttributes: (form) => ({
    name: form.name,
    history_mode: form.history_mode,
    first_messages: (form.first_messages || []).map((m) => String(m || '').trim()).filter((m) => m !== ''),
    default_llm_configuration_id: form.default_llm_configuration_id,
    handoff_message_block_id: form.handoff_message_block_id,
    max_tool_rounds: form.max_tool_rounds,
    context_soft_limit_percent: form.context_soft_limit_percent,
    max_file_size_bytes: Math.max(1, Number(form.max_file_size_mb || 500)) * 1024 * 1024,
    ...(compatibleTagBindingsPayload.value === undefined
      ? {}
      : { compatible_configuration_tag_bindings: compatibleTagBindingsPayload.value }),
    ...(bindings.dirty.value ? { knowledge_block_bindings: bindings.payload.value } : {}),
    ...(toolBindings.dirty.value ? { tool_bindings: toolBindings.payload.value } : {}),
  }),
  normalizeForDirty: (form) => ({
    name: form.name,
    history_mode: form.history_mode,
    first_messages: form.first_messages,
    default_llm_configuration_id: form.default_llm_configuration_id,
    handoff_message_block_id: form.handoff_message_block_id,
    max_tool_rounds: form.max_tool_rounds,
    context_soft_limit_percent: form.context_soft_limit_percent,
    max_file_size_mb: form.max_file_size_mb,
    can_edit: form.can_edit,
    shared_incoming: form.shared_incoming,
    shared_outgoing: form.shared_outgoing,
  }),
  duplicatePath: (id) => `/api/ash/bots/${id}/duplicate`,
  documentQuery: () => botDocumentQuery(),
  onDocument: (payload) => {
    applyBotDocument(payload);
  },
});

const bindings = useKnowledgeBlockBindingsDraft({});
const toolBindings = useBotToolBindings();
const personalBlocks = usePersonalBotBindings(editor.numericId, 'knowledge_block');
const personalTools = usePersonalBotBindings(editor.numericId, 'tool_instance');

const includedConfigurationTags = ref<ConfigurationTagRow[]>([]);
const compatibleTagBindingsLoading = ref(false);
const compatibleTagBindingsError = ref<string | null>(null);
const currentCompatibleTagBindings = ref<CompatibleTagBindingRow[]>([]);
const draftCompatibleTagIds = ref<number[]>([]);
const compatibleTagsPickerOpen = ref(false);
const includedLlmConfigurationOptions = ref<LlmConfigurationOption[]>([]);

const configurationTagsQuery = useQuery<ConfigurationTagRow[]>({
  queryKey: serverStateKeys.reference('llm-configuration-tags', 'editable-list'),
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams();
    params.set('sort', 'name');
    params.set('editable_only', 'true');
    params.set('fields[llm-configuration-tags]', 'name');
    const payload = await jsonApiList('/api/ash/llm-configuration-tags', params, { signal });
    return (payload.data || [])
      .map((resource) => parseConfigurationTagRow(resource))
      .filter((tag): tag is ConfigurationTagRow => Boolean(tag));
  },
});

const allConfigurationTags = computed(() => {
  const byId = new Map<number, ConfigurationTagRow>();
  for (const tag of includedConfigurationTags.value) byId.set(tag.id, tag);
  for (const tag of configurationTagsQuery.data.value || []) byId.set(tag.id, tag);
  return Array.from(byId.values()).sort((a, b) => a.name.localeCompare(b.name) || a.id - b.id);
});
const configurationTagsLoading = computed(() => configurationTagsQuery.isPending.value);
const configurationTagsError = computed(() => {
  if (configurationTagsQuery.data.value || !configurationTagsQuery.error.value) return null;
  const message =
    configurationTagsQuery.error.value instanceof Error
      ? configurationTagsQuery.error.value.message
      : 'Failed to load tags.';
  return message.startsWith('HTTP 403') || message.startsWith('HTTP 401') ? null : message;
});

function parseLlmConfigurationOption(resource: JsonApiResource | null | undefined): LlmConfigurationOption | null {
  if (!resource) return null;
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  return {
    id,
    model_name: String(attrs.model_name || '').trim(),
    note: String(attrs.note || '').trim(),
    enabled: Boolean(attrs.enabled),
  };
}

function configurationOptionLabel(config: LlmConfigurationOption) {
  const model = config.model_name.trim();
  const note = config.note.trim();
  const label = model && note ? `${model} (${note})` : model || note || `Config #${config.id}`;
  return config.enabled ? label : `${label} (disabled)`;
}

const llmConfigurationsQuery = useQuery<LlmConfigurationOption[]>({
  queryKey: serverStateKeys.reference('llm-configurations', 'bot-editor'),
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams();
    params.set('sort', 'model_name');
    params.set('fields[llm-configurations]', 'model_name,note,enabled');
    const payload = await jsonApiList('/api/ash/llm-configurations', params, { signal });
    return (payload.data || [])
      .map(parseLlmConfigurationOption)
      .filter((item): item is LlmConfigurationOption => Boolean(item));
  },
});

const llmConfigurationOptions = computed(() => {
  const byId = new Map<number, LlmConfigurationOption>();
  for (const option of includedLlmConfigurationOptions.value) byId.set(option.id, option);
  for (const option of llmConfigurationsQuery.data.value || []) byId.set(option.id, option);
  return Array.from(byId.values()).sort(
    (a, b) => configurationOptionLabel(a).localeCompare(configurationOptionLabel(b)) || a.id - b.id
  );
});
const llmConfigurationsLoading = computed(() => llmConfigurationsQuery.isPending.value);
const llmConfigurationsError = computed(() => {
  if (llmConfigurationsQuery.data.value || !llmConfigurationsQuery.error.value) return null;
  return llmConfigurationsQuery.error.value instanceof Error
    ? llmConfigurationsQuery.error.value.message
    : 'Failed to load configurations.';
});

const attachedCompatibleTags = computed(() => {
  const tagMap = new Map<number, ConfigurationTagRow>();
  for (const tag of allConfigurationTags.value) tagMap.set(tag.id, tag);
  for (const binding of currentCompatibleTagBindings.value) {
    const name = String(binding.tag_name || '').trim();
    if (!name) continue;
    tagMap.set(binding.llm_configuration_tag_id, { id: binding.llm_configuration_tag_id, name });
  }
  return draftCompatibleTagIds.value.map((id) => tagMap.get(id) || { id, name: `Tag #${id}` });
});

function mergeConfigurationTags(tags: ConfigurationTagRow[]) {
  const byId = new Map<number, ConfigurationTagRow>();

  for (const tag of includedConfigurationTags.value) byId.set(tag.id, tag);
  for (const tag of tags) byId.set(tag.id, tag);

  includedConfigurationTags.value = Array.from(byId.values());
}

const compatibleTagBindingsDirty = computed(() => {
  const original = normalizeTagIds(currentCompatibleTagBindings.value.map((binding) => binding.llm_configuration_tag_id));
  const draft = normalizeTagIds(draftCompatibleTagIds.value);
  return JSON.stringify(original) !== JSON.stringify(draft);
});

const compatibleTagBindingsPayload = computed(() => {
  const existingByTagId = new Map<number, CompatibleTagBindingRow>();
  for (const binding of currentCompatibleTagBindings.value) existingByTagId.set(binding.llm_configuration_tag_id, binding);

  return normalizeTagIds(draftCompatibleTagIds.value).map((tagId) => {
    const existing = existingByTagId.get(tagId);
    return existing ? { id: existing.id, llm_configuration_tag_id: tagId } : { llm_configuration_tag_id: tagId };
  });
});

function resetCompatibleTagBindings(bindings: CompatibleTagBindingRow[] = []) {
  currentCompatibleTagBindings.value = bindings;
  draftCompatibleTagIds.value = normalizeTagIds(bindings.map((binding) => binding.llm_configuration_tag_id));
  compatibleTagBindingsError.value = null;
}

function applyBotDocument(payload: JsonApiSingleResponse) {
  const includedIndex = createJsonApiIncludedIndex(payload.included);
  const root = payload.data;

  includedKnowledgeBlocks.value = [];
  includedConfigurationTags.value = [];
  includedToolLibrary.value = [];
  includedLlmConfigurationOptions.value = [
    parseLlmConfigurationOption(relatedResource(root, 'default_llm_configuration', includedIndex)),
  ].filter((option): option is LlmConfigurationOption => Boolean(option));

  const knowledgeBlockBindingResources = relatedResources(root, 'knowledge_block_bindings', includedIndex);
  const personalBlockResources = relatedResources(root, 'user_knowledge_block_bindings', includedIndex);
  personalBlocks.hydrate(personalBlockResources);
  bindings.hydrate(
    knowledgeBlockBindingResources
      .map((resource) => parseKnowledgeBlockBindingItem(resource, includedIndex))
      .filter((item): item is KnowledgeBlockLinkItem => Boolean(item))
  );
  mergeKnowledgeBlocks(
    [...knowledgeBlockBindingResources, ...personalBlockResources]
      .map((resource) => parseKnowledgeBlockOption(relatedResource(resource, 'knowledge_block', includedIndex)))
      .filter((block): block is KnowledgeBlock => Boolean(block))
  );

  const handoffMessageBlock = parseKnowledgeBlockOption(relatedResource(root, 'handoff_message_block', includedIndex));
  if (handoffMessageBlock) mergeKnowledgeBlocks([handoffMessageBlock]);

  const tagBindingResources = relatedResources(root, 'compatible_configuration_tag_bindings', includedIndex);
  mergeConfigurationTags(
    tagBindingResources
      .map((resource) => parseConfigurationTagRow(relatedResource(resource, 'llm_configuration_tag', includedIndex)))
      .filter((tag): tag is ConfigurationTagRow => Boolean(tag))
  );
  resetCompatibleTagBindings(
    tagBindingResources
      .map((resource) => parseCompatibleTagBindingRow(resource, includedIndex))
      .filter((binding): binding is CompatibleTagBindingRow => Boolean(binding))
  );
  compatibleTagBindingsLoading.value = false;
  compatibleTagBindingsError.value = null;

  const toolBindingResources = relatedResources(root, 'tool_bindings', includedIndex);
  const userToolBindingResources = relatedResources(root, 'user_tool_bindings', includedIndex);

  mergeToolLibrary(
    [...toolBindingResources, ...userToolBindingResources]
      .map((resource) => parseToolInstanceOption(relatedResource(resource, 'tool_instance', includedIndex)))
      .filter((tool): tool is ToolInstanceOption => Boolean(tool))
  );

  toolBindings.hydrate(
    toolBindingResources
      .map((resource) => parseBotToolBindingRow(resource, includedIndex))
      .filter((binding): binding is BotToolBindingRow => Boolean(binding))
  );

  personalTools.hydrate(userToolBindingResources);
}

const toggleCompatibleTag = (tagId: number) => {
  const next = new Set(draftCompatibleTagIds.value);
  if (next.has(tagId)) next.delete(tagId);
  else next.add(tagId);
  draftCompatibleTagIds.value = normalizeTagIds(Array.from(next));
};

const removeCompatibleTag = (tagId: number) => {
  draftCompatibleTagIds.value = draftCompatibleTagIds.value.filter((id) => id !== tagId);
};

const dirty = computed(
  () => editor.dirty.value || bindings.dirty.value || compatibleTagBindingsDirty.value || toolBindings.dirty.value
);
editor.registerDirtySource(
  () => bindings.dirty.value || compatibleTagBindingsDirty.value || toolBindings.dirty.value
);
const saving = computed(() => editor.saving.value || personalBlocks.saving.value || personalTools.saving.value);
const duplicating = editor.duplicating;
const deleting = editor.deleting;
const duplicated = editor.duplicated;
const busy = computed(() => editor.busy.value || saving.value);
const guardDirty = computed(() => dirty.value && !busy.value);
const headerDirty = computed(() => dirty.value && !loading.value && !loadError.value);

useUnsavedChangesGuard(guardDirty);

const form = editor.form;
const errors = editor.errors;
const formErrors = computed(() => errors.formErrors.value);
const isNew = editor.isNew;
const loaded = editor.loaded;
const loading = editor.loading;
const loadError = editor.loadError;
const remoteUpdateAvailable = editor.remoteUpdateAvailable;
const reloadRemoteDocument = editor.reloadRemoteDocument;
const keepEditingRemoteDocument = editor.keepEditingRemoteDocument;
const totalCount = editor.totalCount;
const positionNumber = editor.positionNumber;
const navDisabled = editor.navDisabled;
const goPrev = editor.goPrev;
const goNext = editor.goNext;
const sharedReadonly = computed(() => !isNew.value && form.can_edit === false);
const botTab = useEditorTabState<'blocks' | 'firstMessages' | 'tools' | 'context' | 'configTags'>('bot', 'blocks');
const blocksTabCount = computed(() => bindings.draft.value.length + personalBlocks.rows.value.length);
const toolsTabCount = computed(() => toolBindings.sortedToolBindings.value.length + personalTools.rows.value.length);
const configTagsTabCount = computed(() => draftCompatibleTagIds.value.length);
const firstMessagesTabCount = computed(() => form.first_messages.length);
const save = async () => {
  if (busy.value || sharedReadonly.value) return;
  await editor.save();
};
const cancelChanges = () => {
  if (busy.value) return;
  editor.reset();
  bindings.reset();
  resetCompatibleTagBindings(currentCompatibleTagBindings.value.map((binding) => ({ ...binding })));
  toolBindings.reset();
};
const remove = editor.remove;
const duplicate = editor.duplicate;
const createNew = editor.createNew;
const goList = editor.goList;
const imageInput = ref<HTMLInputElement | null>(null);

const triggerImageUpload = () => imageInput.value?.click();

const formatBytes = (value: number) => {
  const n = Number(value || 0);
  if (n < 1024) return `${n} B`;
  const kb = n / 1024;
  if (kb < 1024) return `${kb.toFixed(1)} KB`;
  const mb = kb / 1024;
  return `${mb.toFixed(1)} MB`;
};

const handleImageSelected = async (event: Event) => {
  const target = event.target as HTMLInputElement | null;
  const file = target?.files?.[0];
  if (target) target.value = '';
  const botId = editor.numericId.value;
  if (!file || isNew.value || botId == null) return;

  try {
    const response = await uploadBotImage(botId, file);
    form.image = response.image;
  } catch (error) {
    console.error(error);
    alert(getApiErrorMessage(error, 'Failed to upload image.'));
  }
};

const removeImage = async () => {
  const botId = editor.numericId.value;
  if (!form.image || isNew.value || botId == null) return;
  if (!window.confirm('Remove image?')) return;

  try {
    const response = await deleteBotImage(botId);
    form.image = response.image;
  } catch (error) {
    console.error(error);
    alert('Failed to remove image.');
  }
};

const addFirstMessage = () => {
  form.first_messages = [...(form.first_messages || []), ''];
};

const removeFirstMessage = (idx: number) => {
  const next = [...(form.first_messages || [])];
  next.splice(idx, 1);
  form.first_messages = next;
};

const moveFirstMessage = (idx: number, delta: number) => {
  const list = [...(form.first_messages || [])];
  const target = idx + delta;
  if (target < 0 || target >= list.length) return;
  const [item] = list.splice(idx, 1);
  list.splice(target, 0, item);
  form.first_messages = list;
};

const includedKnowledgeBlocks = ref<KnowledgeBlock[]>([]);

const knowledgeBlocksQuery = useQuery<KnowledgeBlock[]>({
  queryKey: serverStateKeys.reference('knowledge-blocks', 'bot-editor'),
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams();
    params.set('sort', 'name');
    params.set('fields[knowledge-blocks]', 'name,version,token_count,image,can_edit');
    const payload = await jsonApiList('/api/ash/knowledge-blocks', params, { signal });
    return (payload.data || [])
      .map((resource) => parseKnowledgeBlockOption(resource))
      .filter((block): block is KnowledgeBlock => Boolean(block));
  },
});

const knowledgeBlocks = computed(() => {
  const byId = new Map<number, KnowledgeBlock>();
  for (const block of includedKnowledgeBlocks.value) byId.set(block.id, block);
  for (const block of knowledgeBlocksQuery.data.value || []) byId.set(block.id, block);
  return Array.from(byId.values()).sort((a, b) => a.name.localeCompare(b.name) || a.id - b.id);
});

function mergeKnowledgeBlocks(blocks: KnowledgeBlock[]) {
  const byId = new Map<number, KnowledgeBlock>();

  for (const block of includedKnowledgeBlocks.value) byId.set(block.id, block);
  for (const block of blocks) byId.set(block.id, block);

  includedKnowledgeBlocks.value = Array.from(byId.values());
}

const linkedBlockIds = computed(() => bindings.linkedBlockIds.value);

const blocksById = computed(() => {
  const map = new Map<number, KnowledgeBlock>();
  for (const b of knowledgeBlocks.value || []) map.set(b.id, b);
  return map;
});

const blockName = (id: number) => blocksById.value.get(id)?.name || `Block #${id}`;
const blockImage = (id: number) => blocksById.value.get(id)?.image || null;
const blockVersion = (id: number) => blocksById.value.get(id)?.version || '';
const blockTokenCount = (id: number) => blocksById.value.get(id)?.token_count ?? null;
const selectedHandoffBlock = computed(() =>
  form.handoff_message_block_id ? blocksById.value.get(form.handoff_message_block_id) || null : null
);
const handoffBlockPickerOpen = ref(false);
const handoffBlockPickerSelected = ref<number[]>([]);

function openHandoffBlockPicker() {
  if (sharedReadonly.value) return;
  handoffBlockPickerSelected.value = form.handoff_message_block_id ? [form.handoff_message_block_id] : [];
  handoffBlockPickerOpen.value = true;
}

function setHandoffMessageBlock(blockIds: number[]) {
  const blockId = blockIds.find((id) => typeof id === 'number' && id > 0) ?? null;
  form.handoff_message_block_id = blockId;
  errors.clearField('handoff_message_block_id');
}

function clearHandoffMessageBlock() {
  form.handoff_message_block_id = null;
  handoffBlockPickerSelected.value = [];
  errors.clearField('handoff_message_block_id');
}

watch(
  () => editor.idParam.value,
  () => {
    compatibleTagsPickerOpen.value = false;
    handoffBlockPickerOpen.value = false;
  }
);

const openBlockEditor = (blockId: number) => {
  const ids = [...new Set([...linkedBlockIds.value, ...personalBlocks.rows.value.map((row) => row.targetId)])];
  const recordsetKey = createRecordset(ids);
  stackNav.open({ path: `/catalogs/knowledge-blocks/${blockId}`, query: { recordsetKey } });
};

const newBlockDraft = useKnowledgeBlockNewDraft({
  linkedBlockIds: () => linkedBlockIds.value,
  onBlocksCreated: async (createdIds) => {
    await knowledgeBlocksQuery.refetch({ cancelRefetch: true });
    bindings.addBlocks(createdIds);
  },
  onBlocksRemoved: (removedIds) => {
    bindings.removeBlocks(removedIds);
  },
});

const ownedKnowledgeBlocks = computed(() => (knowledgeBlocksQuery.data.value ?? []).filter((item) => item.can_edit === true));
function addPersonalBlocks(ids: number[]) {
  return personalBlocks.add(ids.filter((id) => ownedKnowledgeBlocks.value.some((item) => item.id === id)));
}
const newPersonalBlock = useKnowledgeBlockNewDraft({
  linkedBlockIds: () => personalBlocks.rows.value.map((row) => row.targetId),
  onBlocksCreated: async (ids) => {
    await knowledgeBlocksQuery.refetch({ cancelRefetch: true });
    await addPersonalBlocks(ids);
  },
});
const blockSections = computed(() => {
  const base = {
    title: 'Knowledge blocks', personal: false, readonly: sharedReadonly.value,
    items: bindings.draft.value, library: knowledgeBlocks.value, error: bindings.error.value,
    add: bindings.addBlocks, create: newBlockDraft.openNewBlock,
    move: bindings.move, remove: bindings.remove, toggle: bindings.setEnabled,
  };
  if (!sharedReadonly.value && !personalBlocks.rows.value.length) return [base];
  return [base, {
    title: 'My blocks for this bot', personal: true, readonly: false,
    items: personalBlocks.rows.value.map((item) => ({ ...item, block: item.targetId })),
    library: ownedKnowledgeBlocks.value, error: personalBlocks.error.value,
    add: addPersonalBlocks, create: newPersonalBlock.openNewBlock,
    move: personalBlocks.move, remove: personalBlocks.remove, toggle: personalBlocks.toggle,
  }];
});

const openToolEditor = (toolInstanceId: number) => {
  if (!toolInstanceId) return;
  const ids = linkedToolInstanceIds.value;
  const recordsetKey = createRecordset(ids);
  stackNav.open({ path: `/catalogs/tools/${toolInstanceId}`, query: { recordsetKey } });
};

const includedToolLibrary = ref<ToolInstanceOption[]>([]);

const toolLibraryQuery = useQuery<ToolInstanceOption[]>({
  queryKey: serverStateKeys.reference('tool-instances', 'bot-editor'),
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams();
    params.set('sort', 'name');
    params.set('fields[tool-instances]', 'name,description,alias,type,outlet_online,can_edit');
    const payload = await jsonApiList('/api/ash/tool-instances', params, { signal });
    return (payload.data || [])
      .map((resource) => parseToolInstanceOption(resource))
      .filter((tool): tool is ToolInstanceOption => Boolean(tool));
  },
});

const toolLibrary = computed(() =>
  mergeToolInstanceOptions(includedToolLibrary.value, toolLibraryQuery.data.value || [])
);
const toolLibraryLoading = computed(() => toolLibraryQuery.isPending.value);
const toolLibraryError = computed(() => {
  if (toolLibraryQuery.data.value || !toolLibraryQuery.error.value) return null;
  return toolLibraryQuery.error.value instanceof Error
    ? toolLibraryQuery.error.value.message
    : 'Failed to load tools.';
});

function mergeToolLibrary(tools: ToolInstanceOption[]) {
  includedToolLibrary.value = mergeToolInstanceOptions(includedToolLibrary.value, tools);
}

async function loadToolLibrary() {
  await toolLibraryQuery.refetch({ cancelRefetch: true });
}

const toolInstanceLibrary = useToolInstanceLibrary(toolLibrary);
const toolLibraryById = toolInstanceLibrary.toolLibraryById;
const ownedToolLibrary = computed(() => (toolLibraryQuery.data.value ?? []).filter((item) => item.can_edit === true));
const toolBindingLabel = (binding: BotToolBindingRow) => toolInstanceLibrary.toolLabel(binding.tool_instance_id);
const toolBindingText = (binding: BotToolBindingRow) => toolInstanceLibrary.toolBindingText(binding.tool_instance_id, binding.alias);
const toolBindingIsOutlet = (binding: BotToolBindingRow) => toolInstanceLibrary.toolIsOutlet(binding.tool_instance_id);
const toolBindingIsOnline = (binding: BotToolBindingRow) => toolInstanceLibrary.toolIsOnline(binding.tool_instance_id);
const personalToolRows = computed(() => personalTools.rows.value.map((row) => ({
  ...row, tool_instance_id: row.targetId, alias: toolLibraryById.value.get(row.targetId)?.alias ?? '',
})));
const personalAliases = computed(() => new Set(personalToolRows.value.filter((row) => row.enabled).map((row) => row.alias)));
const linkedToolInstanceIds = computed(() => [...new Set(
  [...toolBindings.sortedToolBindings.value, ...personalToolRows.value].map((row) => row.tool_instance_id)
)]);

function addBotTools(tools: ToolInstanceOption[]) {
  if (sharedReadonly.value) return;
  for (const tool of tools) toolBindings.add(tool.id, tool.alias);
}

function addPersonalTools(tools: ToolInstanceOption[]) {
  const owned = new Set(ownedToolLibrary.value.map((tool) => tool.id));
  return personalTools.add(tools.map((tool) => tool.id).filter((id) => owned.has(id)));
}

const toolSections = computed(() => {
  const base = {
    title: 'Tool bindings', personal: false, readonly: sharedReadonly.value,
    items: toolBindings.sortedToolBindings.value, library: toolLibrary.value, error: toolBindings.error.value,
    add: addBotTools, move: toolBindings.move, remove: toolBindings.remove, toggle: toolBindings.toggle,
  };
  if (!sharedReadonly.value && !personalTools.rows.value.length) return [base];
  return [base, {
    title: 'My tools for this bot', personal: true, readonly: false,
    items: personalToolRows.value, library: ownedToolLibrary.value, error: personalTools.error.value,
    add: addPersonalTools, move: personalTools.move, remove: personalTools.remove, toggle: personalTools.toggle,
  }];
});

const shareModalOpen = ref(false);
const shareOpening = ref(false);
const shareSaving = ref(false);
const shareState = ref<BotShareState | null>(null);
const shareGroups = ref<Group[]>([]);

watch(() => editor.numericId.value, (botId) => {
  shareModalOpen.value = false;
  personalBlocks.error.value = personalTools.error.value = '';
  if (botId) return;
  bindings.hydrate([]);
  resetCompatibleTagBindings([]);
  compatibleTagBindingsLoading.value = false;
  toolBindings.hydrate([]);
  personalBlocks.hydrate([]);
  personalTools.hydrate([]);
}, { immediate: true });

const shareGroupsQuery = useQuery<Group[]>({
  queryKey: serverStateKeys.reference('user-groups', 'share-picker'),
  queryFn: async ({ signal }) => {
    const payload = await api.get<{ groups: Group[] }>('/api/bff/me/groups', { signal });
    return Array.isArray(payload.groups) ? payload.groups : [];
  },
});

const botSharesQueryKey = computed(() =>
  serverStateKeys.detail('bot-shares', editor.numericId.value ?? 'new', 'share-modal')
);
const botSharesQuery = useQuery<BotShareState>({
  queryKey: botSharesQueryKey,
  enabled: computed(
    () =>
      loaded.value && !isNew.value &&
      !sharedReadonly.value &&
      !editor.deleting.value &&
      editor.numericId.value != null
  ),
  queryFn: ({ queryKey, signal }) => {
    const botId = toIntId(String(queryKey[3] ?? ''));
    if (!botId) throw new Error('Invalid bot id.');
    return api.get<BotShareState>(`/api/bff/bots/${botId}/shares`, { signal });
  },
});
const hasOutgoingShares = computed(() => {
  const groupIds = botSharesQuery.data.value?.group_ids;
  return Array.isArray(groupIds) ? groupIds.length > 0 : form.shared_outgoing;
});
async function openShareModal() {
  const id = editor.numericId.value;
  if (!id || sharedReadonly.value || shareOpening.value) return;
  shareOpening.value = true;
  try {
    const [groups, shares] = await Promise.all([shareGroupsQuery.refetch(), botSharesQuery.refetch()]);
    if (editor.numericId.value !== id) return;
    if (groups.error) throw groups.error;
    if (shares.error) throw shares.error;
    if (!shares.data) throw new Error('Failed to load sharing settings.');
    shareGroups.value = groups.data ?? [];
    shareState.value = shares.data;
    shareModalOpen.value = true;
  } catch (error) {
    alert(getApiErrorMessage(error, 'Failed to load sharing settings.'));
  } finally {
    shareOpening.value = false;
  }
}

async function saveSharing(payload: BotShareChanges) {
  const id = editor.numericId.value;
  if (!id || sharedReadonly.value || shareSaving.value) return;
  shareSaving.value = true;
  try {
    const response = await api.put<BotShareState>(`/api/bff/bots/${id}/shares`, payload);
    serverStateQueryClient.setQueryData(serverStateKeys.detail('bot-shares', id, 'share-modal'), response);
    if (editor.numericId.value === id) shareModalOpen.value = false;
  } catch (error) {
    alert(getApiErrorMessage(error, 'Failed to save sharing settings.'));
  } finally {
    shareSaving.value = false;
  }
}
</script>

<style scoped>
.share-banner {
  display: flex;
  gap: 8px;
  align-items: center;
  border-color: var(--color-info-border);
  background: var(--color-info-bg);
}

.bot-avatar,
.bot-handoff {
  display: flex;
  flex-wrap: wrap;
  align-items: center;
  gap: 12px;
}

.bot-avatar__info {
  display: flex;
  flex: 1 1 160px;
  flex-direction: column;
  gap: 2px;
  min-width: 0;
}

.bot-avatar__filename {
  overflow: hidden;
  font-weight: 600;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.bot-handoff__block {
  flex: 1 1 240px;
  min-width: 0;
}
</style>
