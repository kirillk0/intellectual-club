<template>
  <div class="stack">
    <CrudHeader
      title="LLM Configuration"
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
      @save="saveWithValidation"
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
          :disabled="disabled"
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
      <strong>Shared with you.</strong> This configuration is read-only. Duplicate it to create an editable copy.
    </div>

    <fieldset class="stack" :disabled="loading || busy || Boolean(loadError)">
      <div class="card stack">
        <div v-if="formErrors.length" class="error-text">{{ formErrors.join(' ') }}</div>

        <div class="stack">
          <label :class="{ 'field-error': errors.hasField('provider_id') }">
            Provider
            <select v-model="providerModel" class="full" :disabled="sharedReadonly" @change="errors.clearField('provider_id')">
              <option :value="''">Select a provider…</option>
              <option v-for="p in providerOptions" :key="p.id" :value="String(p.id)">
                {{ p.name }}
              </option>
            </select>
            <div v-if="errors.hasField('provider_id')" class="error-text">{{ errors.messageFor('provider_id') }}</div>
          </label>

          <label :class="{ 'field-error': errors.hasField('model_name') }">
            Model name
            <EditableCombobox
              :model-value="form.model_name"
              :options="visibleModelOptions"
              :disabled="sharedReadonly"
              toggle-label="Show model options"
              @update:modelValue="setModelName"
            />
            <div v-if="errors.hasField('model_name')" class="error-text">{{ errors.messageFor('model_name') }}</div>
            <div v-else-if="modelsLoading" class="muted small-text">Loading model options…</div>
            <div v-else-if="modelsError" class="muted small-text">Model list unavailable.</div>
          </label>

          <label :class="{ 'field-error': errors.hasField('note') }">
            Note
            <input
              v-model="form.note"
              class="full"
              placeholder="Optional"
              :disabled="sharedReadonly"
              @input="errors.clearField('note')"
            />
            <div v-if="errors.hasField('note')" class="error-text">{{ errors.messageFor('note') }}</div>
          </label>
        </div>

        <div class="tabs">
          <button
            class="tab"
            :class="{ active: configTab === 'settings' }"
            type="button"
            @click="configTab = 'settings'"
          >
            Settings
          </button>
          <button
            class="tab"
            :class="{ active: configTab === 'parameters' }"
            type="button"
            @click="configTab = 'parameters'"
          >
            Parameters
          </button>
          <button class="tab" :class="{ active: configTab === 'tags' }" type="button" @click="configTab = 'tags'">
            Tags ({{ tagsTabCount }})
          </button>
          <button class="tab" :class="{ active: configTab === 'blocks' }" type="button" @click="configTab = 'blocks'">
            Blocks ({{ blocksTabCount }})
          </button>
        </div>

        <div v-if="configTab === 'settings'" class="settings-sections">
          <section class="settings-section">
            <header class="settings-section__header">
              <h3 class="settings-section__title">Generation</h3>
              <p class="settings-section__description">
                Default leaves the parameter out of the request, so a value from the Parameters tab applies.
              </p>
            </header>

            <div class="settings-grid">
              <div class="settings-field" :class="{ 'field-error': errors.hasField('temperature') }">
                <label class="settings-field__label" for="llm-configuration-temperature-mode">Temperature</label>
                <div class="settings-field__inline">
                  <select
                    id="llm-configuration-temperature-mode"
                    v-model="temperatureMode"
                    :disabled="sharedReadonly"
                  >
                    <option value="default">Default</option>
                    <option value="custom">Custom</option>
                  </select>
                  <input
                    v-if="temperatureMode === 'custom'"
                    v-model.number="temperatureModel"
                    class="settings-field__number"
                    type="number"
                    min="0"
                    max="2"
                    step="any"
                    aria-label="Temperature"
                    :disabled="sharedReadonly"
                  />
                </div>
                <div v-if="errors.hasField('temperature')" class="error-text">
                  {{ errors.messageFor('temperature') }}
                </div>
              </div>

              <div class="settings-field" :class="{ 'field-error': errors.hasField('reasoning_effort') }">
                <label class="settings-field__label" for="llm-configuration-reasoning-effort">Reasoning effort</label>
                <select
                  id="llm-configuration-reasoning-effort"
                  v-model="reasoningEffortModel"
                  class="full"
                  :disabled="sharedReadonly"
                >
                  <option value="">Default</option>
                  <option v-for="option in reasoningEffortOptions" :key="option.value" :value="option.value">
                    {{ option.label }}
                  </option>
                </select>
                <div class="settings-field__hint">Available levels depend on the selected model.</div>
                <div v-if="errors.hasField('reasoning_effort')" class="error-text">
                  {{ errors.messageFor('reasoning_effort') }}
                </div>
              </div>
            </div>
          </section>

          <section class="settings-section">
            <header class="settings-section__header">
              <h3 class="settings-section__title">Capabilities</h3>
            </header>

            <div class="settings-checks">
              <label class="settings-check" :class="{ 'settings-check--unavailable': hostedWebSearchUnavailable }">
                <input
                  id="llm-configuration-web-search-enabled"
                  v-model="form.web_search_enabled"
                  type="checkbox"
                  :disabled="webSearchDisabled"
                />
                <span class="settings-check__body">
                  <span class="settings-check__title">Hosted web search</span>
                  <span v-if="hostedWebSearchUnavailable" class="settings-field__hint">
                    Hosted web search is not available for this provider type.
                  </span>
                  <span v-else class="settings-field__hint">Uses the provider's hosted web search tool.</span>
                </span>
              </label>

              <label class="settings-check">
                <input v-model="form.supports_cache_control" type="checkbox" :disabled="sharedReadonly" />
                <span class="settings-check__body">
                  <span class="settings-check__title">Supports cache control</span>
                  <span class="settings-field__hint">
                    Adds explicit prompt cache breakpoints to requests if the provider supports them.
                  </span>
                </span>
              </label>

              <label class="settings-check">
                <input v-model="form.supports_image_input" type="checkbox" :disabled="sharedReadonly" />
                <span class="settings-check__body">
                  <span class="settings-check__title">Supports image input</span>
                  <span class="settings-field__hint">Images from messages are passed to the model.</span>
                </span>
              </label>

              <label class="settings-check" :class="{ 'settings-check--unavailable': audioInputUnavailable }">
                <input
                  id="llm-configuration-audio-input"
                  v-model="form.supports_audio_input"
                  type="checkbox"
                  :disabled="sharedReadonly || !audioInputSupported"
                />
                <span class="settings-check__body">
                  <span class="settings-check__title">Supports audio input</span>
                  <span v-if="audioInputUnavailable" class="settings-field__hint">
                    Audio input is not available for this provider type.
                  </span>
                  <span v-else class="settings-field__hint">Audio from messages and tools is passed to the model.</span>
                </span>
              </label>

              <label class="settings-check">
                <input v-model="form.fix_role_alteration" type="checkbox" :disabled="sharedReadonly" />
                <span class="settings-check__body">
                  <span class="settings-check__title">Fix role alteration</span>
                  <span class="settings-field__hint">
                    Makes the history start and end with a non-empty user message, for models that require strict
                    role alternation.
                  </span>
                </span>
              </label>
            </div>
          </section>

          <section class="settings-section">
            <header class="settings-section__header">
              <h3 class="settings-section__title">Limits</h3>
            </header>

            <div class="settings-grid">
              <div class="settings-field" :class="{ 'field-error': errors.hasField('timeout_seconds') }">
                <label class="settings-field__label" for="llm-configuration-timeout">Timeout (seconds)</label>
                <input
                  id="llm-configuration-timeout"
                  v-model.number="form.timeout_seconds"
                  type="number"
                  min="1"
                  class="full"
                  :disabled="sharedReadonly"
                  @input="errors.clearField('timeout_seconds')"
                />
                <div v-if="errors.hasField('timeout_seconds')" class="error-text">
                  {{ errors.messageFor('timeout_seconds') }}
                </div>
              </div>

              <div class="settings-field" :class="{ 'field-error': errors.hasField('context_length') }">
                <label class="settings-field__label" for="llm-configuration-context-length">Context length</label>
                <input
                  id="llm-configuration-context-length"
                  v-model.number="contextLengthModel"
                  type="number"
                  min="1"
                  class="full"
                  placeholder="Auto"
                  :disabled="sharedReadonly"
                  @input="errors.clearField('context_length')"
                />
                <div v-if="errors.hasField('context_length')" class="error-text">
                  {{ errors.messageFor('context_length') }}
                </div>
              </div>
            </div>
          </section>

          <section class="settings-section">
            <header class="settings-section__header">
              <h3 class="settings-section__title">Manual pricing</h3>
              <p class="settings-section__description">
                USD per 1M tokens. Used only when the provider does not report cost. Fill all three prices or leave
                all three empty.
              </p>
            </header>

            <div class="settings-grid settings-grid--compact">
              <div
                class="settings-field"
                :class="{ 'field-error': errors.hasField('cached_input_price_per_million_tokens') }"
              >
                <label class="settings-field__label" for="llm-configuration-cached-input-price">
                  Cached input price
                </label>
                <input
                  id="llm-configuration-cached-input-price"
                  v-model.number="cachedInputPriceModel"
                  type="number"
                  min="0"
                  step="any"
                  class="full"
                  :disabled="sharedReadonly"
                  @input="clearManualPricingError('cached_input_price_per_million_tokens')"
                />
                <div v-if="errors.hasField('cached_input_price_per_million_tokens')" class="error-text">
                  {{ errors.messageFor('cached_input_price_per_million_tokens') }}
                </div>
              </div>

              <div class="settings-field" :class="{ 'field-error': errors.hasField('cold_input_price_per_million_tokens') }">
                <label class="settings-field__label" for="llm-configuration-cold-input-price">Cold input price</label>
                <input
                  id="llm-configuration-cold-input-price"
                  v-model.number="coldInputPriceModel"
                  type="number"
                  min="0"
                  step="any"
                  class="full"
                  :disabled="sharedReadonly"
                  @input="clearManualPricingError('cold_input_price_per_million_tokens')"
                />
                <div v-if="errors.hasField('cold_input_price_per_million_tokens')" class="error-text">
                  {{ errors.messageFor('cold_input_price_per_million_tokens') }}
                </div>
              </div>

              <div class="settings-field" :class="{ 'field-error': errors.hasField('output_price_per_million_tokens') }">
                <label class="settings-field__label" for="llm-configuration-output-price">Output price</label>
                <input
                  id="llm-configuration-output-price"
                  v-model.number="outputPriceModel"
                  type="number"
                  min="0"
                  step="any"
                  class="full"
                  :disabled="sharedReadonly"
                  @input="clearManualPricingError('output_price_per_million_tokens')"
                />
                <div v-if="errors.hasField('output_price_per_million_tokens')" class="error-text">
                  {{ errors.messageFor('output_price_per_million_tokens') }}
                </div>
              </div>
            </div>

            <div v-if="manualPricingError" class="error-text">{{ manualPricingError }}</div>
          </section>

          <section class="settings-section">
            <header class="settings-section__header">
              <h3 class="settings-section__title">Status</h3>
            </header>

            <label class="settings-check">
              <input v-model="form.enabled" type="checkbox" :disabled="sharedReadonly" />
              <span class="settings-check__body">
                <span class="settings-check__title">Enabled</span>
              </span>
            </label>
          </section>
        </div>

        <div v-else-if="configTab === 'parameters'" class="stack">
          <div class="flex" style="justify-content: space-between; align-items: center; gap: 10px">
            <strong>Parameters</strong>
            <button type="button" @click="resetParametersText" :disabled="saving || sharedReadonly">Reset JSON</button>
          </div>

          <JsonCodeEditor
            :model-value="parametersText"
            :error="parametersError"
            :readonly="parametersEditorReadonly"
            label="Parameters"
            placeholder="{ }"
            @update:modelValue="setParametersText"
          />
          <div v-if="parametersError" class="error-text">{{ parametersError }}</div>
          <div class="muted">This JSON is validated on input and must be an object.</div>
        </div>

        <div v-else-if="configTab === 'tags'" class="stack">
          <div class="flex" style="justify-content: space-between; align-items: center; gap: 10px">
            <strong>Tags</strong>
            <button type="button" @click="tagsPickerOpen = true" :disabled="saving || tagsLoading || sharedReadonly">
              Add tags
            </button>
          </div>

          <p v-if="tagsLoading" class="muted">Loading…</p>
          <p v-else-if="tagsError" class="error-text">{{ tagsError }}</p>

          <div v-else-if="attachedTags.length" class="list">
            <div v-for="tag in attachedTags" :key="tag.id" class="row" style="align-items: center; gap: 8px">
              <div style="font-weight: 600; min-width: 0; overflow: hidden; text-overflow: ellipsis">
                {{ tag.name }}
              </div>
              <button type="button" :disabled="saving || sharedReadonly" @click="removeTag(tag.id)">Remove</button>
            </div>
          </div>
          <p v-else class="muted">No tags.</p>

          <p v-if="tagBindingsLoading" class="muted">Loading bindings…</p>
          <p v-else-if="tagBindingsError" class="error-text">{{ tagBindingsError }}</p>
          <p v-if="tagBindingsDirty" class="muted">Tag changes will be saved when you save the configuration.</p>
        </div>

        <div v-else class="stack">
          <KnowledgeBlockLinksCard
            title="Knowledge blocks"
            :items="bindings.draft.value"
            :blockName="blockName"
            :blockImage="blockImage"
            :blockVersion="blockVersion"
            :metaText="blockMetaText"
            :addDisabled="!bindings.loaded.value || bindings.loading.value || saving || sharedReadonly"
            :newDisabled="saving || sharedReadonly"
            :openable="true"
            :readonly="!bindings.loaded.value || bindings.loading.value || saving || sharedReadonly"
            @add="openPicker"
            @new="openNewBlock"
            @open="openBlockEditor"
            @move="(item, delta) => bindings.move(item.id, delta)"
            @remove="(id) => bindings.remove(id)"
            @toggle="(item, enabled) => bindings.setEnabled(item.id, enabled)"
          >
            <template #item-secondary-actions="{ item }">
              <button
                type="button"
                class="kb-placement-toggle"
                :disabled="!bindings.loaded.value || bindings.loading.value || saving || sharedReadonly"
                :aria-label="placementButtonLabel(item)"
                :title="placementButtonLabel(item)"
                @click.stop="toggleBindingSelection(item.id)"
              >
                {{ placementButtonText(item) }}
              </button>
            </template>

            <template #note>
              <div v-if="bindings.loading.value" class="muted" style="margin-top: 6px">Loading…</div>
              <div v-else-if="bindings.error.value" class="error-text" style="margin-top: 6px">
                {{ bindings.error.value }}
              </div>
              <div v-else-if="isNew" class="muted" style="margin-top: 6px">
                Links will be saved when you save the configuration.
              </div>
            </template>
          </KnowledgeBlockLinksCard>
        </div>
      </div>
    </fieldset>

    <KnowledgeBlocksPickerModal
      v-model:open="pickerOpen"
      v-model:selected="pickerSelected"
      title="Select blocks"
      :blocks="knowledgeBlocks"
      :disabledBlockIds="linkedBlockIds"
      confirmLabel="Add"
      @confirm="addSelectedBlocks"
    />

    <LlmConfigurationTagsPickerModal
      v-model:open="tagsPickerOpen"
      title="Select tags"
      :tags="allTags"
      :selectedTagIds="draftTagIds"
      :loading="tagsLoading"
      :error="tagsError"
      @toggle="toggleTag"
    />

    <ShareWithGroupsModal
      v-model:open="shareModalOpen"
      title="Share configuration"
      :groups="shareGroups"
      :selectedGroupIds="sharedGroupIds"
      :loading="shareLoading"
      :saving="shareSaving"
      @save="saveSharing"
    />
  </div>

</template>

<script setup lang="ts">
import { computed, defineAsyncComponent, h, ref, watch } from 'vue';
import { useQuery } from '@tanstack/vue-query';
import { useRoute } from 'vue-router';
import { api } from '@/api/client';
import CrudHeader from '@/components/CrudHeader.vue';
import RemoteUpdateNotice from '@/components/RemoteUpdateNotice.vue';
import EditableCombobox from '@/components/EditableCombobox.vue';
import ShareToolbarButton from '@/components/ShareToolbarButton.vue';
import KnowledgeBlockLinksCard from '@/components/KnowledgeBlockLinksCard.vue';
import KnowledgeBlocksPickerModal from '@/components/KnowledgeBlocksPickerModal.vue';
import LlmConfigurationTagsPickerModal from '@/components/LlmConfigurationTagsPickerModal.vue';
import ShareWithGroupsModal from '@/components/ShareWithGroupsModal.vue';
import { useCrudEditor } from '@/features/catalogs/model/useCrudEditor';
import { useEditorTabState } from '@/features/catalogs/model/useEditorUiState';
import { useKnowledgeBlockBindingsDraft } from '@/features/catalogs/model/useKnowledgeBlockBindingsDraft';
import { useKnowledgeBlockNewDraft } from '@/features/catalogs/model/useKnowledgeBlockNewDraft';
import { useUnsavedChangesGuard } from '@/features/catalogs/model/useUnsavedChangesGuard';
import { createRecordset } from '@/features/catalogs/model/recordsets';
import { parseImageAsset } from '@/features/media/image';
import { serverStateKeys, serverStateQueryClient } from '@/features/serverState/queryClient';
import { useStackNavigation } from '@/features/stack/useStackNavigation';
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
import type { Group, KnowledgeBlock } from '@/types/api';
import { LOADING_NOTICE_DELAY_MS } from '@/features/app/delayedVisibility';

const JsonCodeEditor = defineAsyncComponent({
  loader: () => import('@/features/catalogs/components/JsonCodeEditor.vue'),
  delay: LOADING_NOTICE_DELAY_MS,
  loadingComponent: {
    setup: () => () => h('div', { class: 'muted json-code-editor-loading', 'aria-live': 'polite' }, 'Loading editor…'),
  },
});

type ConfigurationForm = {
  provider_id: number | null;
  model_name: string;
  note: string;
  parameters: Record<string, unknown>;
  temperature: number | null;
  reasoning_effort: ReasoningEffort | null;
  web_search_enabled: boolean;
  enabled: boolean;
  timeout_seconds: number;
  context_length: number | null;
  cold_input_price_per_million_tokens: number | null;
  cached_input_price_per_million_tokens: number | null;
  output_price_per_million_tokens: number | null;
  supports_cache_control: boolean;
  supports_image_input: boolean;
  supports_audio_input: boolean;
  fix_role_alteration: boolean;
  can_edit: boolean;
  shared_incoming: boolean;
  shared_outgoing: boolean;
};

type ReasoningEffort = 'none' | 'minimal' | 'low' | 'medium' | 'high' | 'xhigh' | 'max';
type TemperatureMode = 'default' | 'custom';

type ProviderOption = { id: number; name: string; type: string };
type ProviderTypeMetadata = { type: string; supports_hosted_web_search: boolean; supports_audio_input: boolean };
type ProviderTypesResponse = { types?: ProviderTypeMetadata[] };
type ProviderModelOption = {
  id: string;
  label: string;
  context_length?: number | null;
  supports_image_input?: boolean | null;
  supports_audio_input?: boolean | null;
};
type ConfigurationTagRow = { id: number; name: string };
type ConfigurationTagBindingRow = { id: number; llm_configuration_tag_id: number; tag_name: string };

const CONFIGURATION_DOCUMENT_INCLUDE = [
  'provider',
  'knowledge_block_bindings.knowledge_block',
  'tag_bindings.llm_configuration_tag',
].join(',');

const route = useRoute();
const stackNav = useStackNavigation();

const reasoningEffortOptions: Array<{ value: ReasoningEffort; label: string }> = [
  { value: 'none', label: 'None' },
  { value: 'minimal', label: 'Minimal' },
  { value: 'low', label: 'Low' },
  { value: 'medium', label: 'Medium' },
  { value: 'high', label: 'High' },
  { value: 'xhigh', label: 'XHigh' },
  { value: 'max', label: 'Max' },
];

const reasoningEffortValues = new Set<ReasoningEffort>(reasoningEffortOptions.map((option) => option.value));

function normalizeTemperature(value: unknown): number | null {
  if (value === null || value === undefined || value === '') return null;
  const parsed = typeof value === 'number' ? value : Number(value);
  return Number.isFinite(parsed) ? parsed : null;
}

function normalizeReasoningEffort(value: unknown): ReasoningEffort | null {
  return typeof value === 'string' && reasoningEffortValues.has(value as ReasoningEffort)
    ? (value as ReasoningEffort)
    : null;
}

function defaultParameters() {
  return {};
}

function normalizeTagIds(ids: number[]) {
  return Array.from(new Set((ids || []).filter((id): id is number => typeof id === 'number' && id > 0))).sort(
    (a, b) => a - b
  );
}

function parseDefaultTagIds() {
  const raw = Array.isArray(route.query.defaultTagId) ? route.query.defaultTagId : [route.query.defaultTagId];
  return normalizeTagIds(raw.map((value) => toIntId(value as any)).filter((id): id is number => Boolean(id)));
}

function fromApi(resource: JsonApiResource): Partial<ConfigurationForm> {
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const parameters = attrs.parameters && typeof attrs.parameters === 'object' ? (attrs.parameters as any) : {};
  return {
    provider_id:
      (typeof attrs.provider_id === 'number' ? attrs.provider_id : toIntId(attrs.provider_id as any)) ??
      relationshipId(resource, 'provider'),
    model_name: String(attrs.model_name || ''),
    note: String(attrs.note || ''),
    parameters,
    temperature: normalizeTemperature(attrs.temperature),
    reasoning_effort: normalizeReasoningEffort(attrs.reasoning_effort),
    web_search_enabled: Boolean(attrs.web_search_enabled),
    enabled: typeof attrs.enabled === 'boolean' ? attrs.enabled : Boolean(attrs.enabled),
    timeout_seconds: typeof attrs.timeout_seconds === 'number' ? attrs.timeout_seconds : Number(attrs.timeout_seconds || 120),
    context_length:
      typeof attrs.context_length === 'number' ? attrs.context_length : toIntId(attrs.context_length as any),
    cold_input_price_per_million_tokens: normalizeTemperature(attrs.cold_input_price_per_million_tokens),
    cached_input_price_per_million_tokens: normalizeTemperature(attrs.cached_input_price_per_million_tokens),
    output_price_per_million_tokens: normalizeTemperature(attrs.output_price_per_million_tokens),
    supports_cache_control: Boolean(attrs.supports_cache_control),
    supports_image_input: Boolean(attrs.supports_image_input),
    supports_audio_input: Boolean(attrs.supports_audio_input),
    fix_role_alteration: Boolean(attrs.fix_role_alteration),
    can_edit: attrs.can_edit !== false,
    shared_incoming: Boolean(attrs.shared_incoming),
    shared_outgoing: Boolean(attrs.shared_outgoing),
  };
}

function configurationDocumentQuery() {
  const qs = new URLSearchParams();
  qs.set('include', CONFIGURATION_DOCUMENT_INCLUDE);
  qs.set('fields[llm-providers]', 'name,type');
  return qs;
}

function parseProviderOption(resource: JsonApiResource | null | undefined): ProviderOption | null {
  if (!resource) return null;
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  return { id, name: String(attrs.name || '').trim(), type: String(attrs.type || '').trim() };
}

function parseConfigurationTagRow(resource: JsonApiResource | null | undefined): ConfigurationTagRow | null {
  if (!resource) return null;
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  return { id, name: String(attrs.name || '').trim() };
}

function parseConfigurationTagBindingRow(
  resource: JsonApiResource,
  includedIndex: ReturnType<typeof createJsonApiIncludedIndex>
): ConfigurationTagBindingRow | null {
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

function parseKnowledgeBlockOption(resource: JsonApiResource | null | undefined): KnowledgeBlock | null {
  if (!resource) return null;
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  return {
    id,
    name: String(attrs.name || ''),
    image: parseImageAsset(attrs.image),
    version: typeof attrs.version === 'string' ? attrs.version : null,
    token_count: typeof attrs.token_count === 'number' ? attrs.token_count : toIntId(attrs.token_count as any),
  } satisfies KnowledgeBlock;
}

function parseKnowledgeBlockBindingItem(
  resource: JsonApiResource,
  includedIndex: ReturnType<typeof createJsonApiIncludedIndex>
) {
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
    selection: attrs.selection === 'top' ? 'top' : 'bottom',
  } as const;
}

const editor = useCrudEditor<ConfigurationForm>({
  type: 'llm-configurations',
  basePath: '/api/ash/llm-configurations',
  indexPath: '/catalogs/llm-configurations',
  editPath: (id) => `/catalogs/llm-configurations/${id}`,
  defaultForm: () => ({
    provider_id: null,
    model_name: '',
    note: '',
    parameters: defaultParameters(),
    temperature: null,
    reasoning_effort: null,
    web_search_enabled: false,
    enabled: true,
    timeout_seconds: 120,
    context_length: null,
    cold_input_price_per_million_tokens: null,
    cached_input_price_per_million_tokens: null,
    output_price_per_million_tokens: null,
    supports_cache_control: false,
    supports_image_input: false,
    supports_audio_input: false,
    fix_role_alteration: false,
    can_edit: true,
    shared_incoming: false,
    shared_outgoing: false,
  }),
  fromApi,
  toAttributes: (form) => ({
    provider_id: form.provider_id,
    model_name: form.model_name,
    note: form.note || null,
    parameters: form.parameters || {},
    temperature: form.temperature,
    reasoning_effort: form.reasoning_effort,
    web_search_enabled: form.web_search_enabled,
    enabled: form.enabled,
    timeout_seconds: form.timeout_seconds,
    context_length: form.context_length,
    cold_input_price_per_million_tokens: form.cold_input_price_per_million_tokens,
    cached_input_price_per_million_tokens: form.cached_input_price_per_million_tokens,
    output_price_per_million_tokens: form.output_price_per_million_tokens,
    supports_cache_control: form.supports_cache_control,
    supports_image_input: form.supports_image_input,
    supports_audio_input: form.supports_audio_input,
    fix_role_alteration: form.fix_role_alteration,
    ...(tagBindingsPayload.value === undefined ? {} : { tag_bindings: tagBindingsPayload.value }),
    ...(bindings.payload.value === undefined ? {} : { knowledge_block_bindings: bindings.payload.value }),
  }),
  normalizeForDirty: (form) => ({
    provider_id: form.provider_id,
    model_name: form.model_name,
    note: form.note,
    parameters: form.parameters,
    temperature: form.temperature,
    reasoning_effort: form.reasoning_effort,
    web_search_enabled: form.web_search_enabled,
    enabled: form.enabled,
    timeout_seconds: form.timeout_seconds,
    context_length: form.context_length,
    cold_input_price_per_million_tokens: form.cold_input_price_per_million_tokens,
    cached_input_price_per_million_tokens: form.cached_input_price_per_million_tokens,
    output_price_per_million_tokens: form.output_price_per_million_tokens,
    supports_cache_control: form.supports_cache_control,
    supports_image_input: form.supports_image_input,
    supports_audio_input: form.supports_audio_input,
    fix_role_alteration: form.fix_role_alteration,
    can_edit: form.can_edit,
    shared_incoming: form.shared_incoming,
    shared_outgoing: form.shared_outgoing,
  }),
  duplicatePath: (id) => `/api/ash/llm-configurations/${id}/duplicate`,
  preserveQueryKeys: ['defaultTagId'],
  documentQuery: () => configurationDocumentQuery(),
  onDocument: (payload) => {
    applyConfigurationDocument(payload);
  },
});

const bindings = useKnowledgeBlockBindingsDraft({
  selectionEnabled: true,
  defaultSelection: 'bottom',
});

const includedTags = ref<ConfigurationTagRow[]>([]);
const tagBindingsLoading = ref(false);
const tagBindingsError = ref<string | null>(null);
const currentTagBindings = ref<ConfigurationTagBindingRow[]>([]);
const draftTagIds = ref<number[]>(parseDefaultTagIds());
const tagsPickerOpen = ref(false);

const tagsQuery = useQuery<ConfigurationTagRow[]>({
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

const allTags = computed(() => {
  const byId = new Map<number, ConfigurationTagRow>();
  for (const tag of includedTags.value) byId.set(tag.id, tag);
  for (const tag of tagsQuery.data.value || []) byId.set(tag.id, tag);
  return Array.from(byId.values()).sort((a, b) => a.name.localeCompare(b.name) || a.id - b.id);
});
const tagsLoading = computed(() => tagsQuery.isPending.value);
const tagsError = computed(() => {
  if (tagsQuery.data.value || !tagsQuery.error.value) return null;
  return tagsQuery.error.value instanceof Error ? tagsQuery.error.value.message : 'Failed to load tags.';
});

const attachedTags = computed(() => {
  const tagMap = new Map<number, ConfigurationTagRow>();
  for (const tag of allTags.value) tagMap.set(tag.id, tag);
  for (const binding of currentTagBindings.value) {
    const name = String(binding.tag_name || '').trim();
    if (!name) continue;
    tagMap.set(binding.llm_configuration_tag_id, { id: binding.llm_configuration_tag_id, name });
  }
  return draftTagIds.value.map((id) => tagMap.get(id) || { id, name: `Tag #${id}` });
});

function mergeConfigurationTags(tags: ConfigurationTagRow[]) {
  const byId = new Map<number, ConfigurationTagRow>();

  for (const tag of includedTags.value) byId.set(tag.id, tag);
  for (const tag of tags) byId.set(tag.id, tag);

  includedTags.value = Array.from(byId.values());
}

const tagBindingsDirty = computed(() => {
  const original = normalizeTagIds(currentTagBindings.value.map((binding) => binding.llm_configuration_tag_id));
  const draft = normalizeTagIds(draftTagIds.value);
  return JSON.stringify(original) !== JSON.stringify(draft);
});

const tagBindingsPayload = computed(() => {
  const existingByTagId = new Map<number, ConfigurationTagBindingRow>();
  for (const binding of currentTagBindings.value) existingByTagId.set(binding.llm_configuration_tag_id, binding);

  return normalizeTagIds(draftTagIds.value).map((tagId) => {
    const existing = existingByTagId.get(tagId);
    return existing ? { id: existing.id, llm_configuration_tag_id: tagId } : { llm_configuration_tag_id: tagId };
  });
});

function resetTagBindingsToDefault() {
  currentTagBindings.value = [];
  draftTagIds.value = parseDefaultTagIds();
  tagBindingsError.value = null;
}

function resetTagBindingsToLoaded(bindings: ConfigurationTagBindingRow[]) {
  currentTagBindings.value = bindings;
  draftTagIds.value = normalizeTagIds(bindings.map((binding) => binding.llm_configuration_tag_id));
  tagBindingsError.value = null;
}

const toggleTag = (tagId: number) => {
  const next = new Set(draftTagIds.value);
  if (next.has(tagId)) next.delete(tagId);
  else next.add(tagId);
  draftTagIds.value = normalizeTagIds(Array.from(next));
};

const removeTag = (tagId: number) => {
  draftTagIds.value = draftTagIds.value.filter((id) => id !== tagId);
};

const dirty = computed(() => editor.dirty.value || bindings.dirty.value || tagBindingsDirty.value);
editor.registerDirtySource(() => bindings.dirty.value || tagBindingsDirty.value);
const saving = computed(() => editor.saving.value);
const duplicating = editor.duplicating;
const deleting = editor.deleting;
const duplicated = editor.duplicated;
const busy = editor.busy;
const guardDirty = computed(() => dirty.value && !busy.value);
const headerDirty = computed(() => dirty.value && !loading.value && !loadError.value);

useUnsavedChangesGuard(guardDirty);

const form = editor.form;
const errors = editor.errors;
const temperatureMode = computed<TemperatureMode>({
  get: () => (form.temperature === null ? 'default' : 'custom'),
  set: (value) => {
    form.temperature = value === 'custom' ? (form.temperature ?? 1.0) : null;
    errors.clearField('temperature');
  },
});
const temperatureModel = computed<number | undefined>({
  get: () => (typeof form.temperature === 'number' ? form.temperature : undefined),
  set: (value) => {
    form.temperature = typeof value === 'number' && Number.isFinite(value) ? value : null;
    errors.clearField('temperature');
  },
});
const reasoningEffortModel = computed<ReasoningEffort | ''>({
  get: () => form.reasoning_effort ?? '',
  set: (value) => {
    form.reasoning_effort = normalizeReasoningEffort(value);
    errors.clearField('reasoning_effort');
  },
});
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
const configTab = useEditorTabState<'settings' | 'parameters' | 'tags' | 'blocks'>('llm-configuration', 'settings');
const tagsTabCount = computed(() => draftTagIds.value.length);
const blocksTabCount = computed(() => bindings.draft.value.length);
const parametersEditorReadonly = computed(
  () => sharedReadonly.value || loading.value || busy.value || Boolean(loadError.value)
);
const save = async () => {
  if (busy.value) return;
  await editor.save();
};
const remove = editor.remove;
const duplicate = editor.duplicate;
const createNew = editor.createNew;
const goList = editor.goList;
const cancelChanges = () => {
  if (busy.value) return;
  editor.reset();
  bindings.reset();
  resetTagBindingsToLoaded(currentTagBindings.value.map((binding) => ({ ...binding })));
  manualPricingError.value = null;
  resetParametersText();
};

const includedProviderOptions = ref<ProviderOption[]>([]);

const providerTypesQuery = useQuery<ProviderTypeMetadata[]>({
  queryKey: serverStateKeys.reference('llm-provider-types', 'metadata'),
  queryFn: async ({ signal }) => {
    const payload = await api.get<ProviderTypesResponse>('/api/bff/llm-provider-types', { signal });
    return Array.isArray(payload.types) ? payload.types : [];
  },
});

const providersQuery = useQuery<ProviderOption[]>({
  queryKey: serverStateKeys.reference('llm-providers', 'configuration-editor'),
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams();
    params.set('sort', 'name');
    params.set('fields[llm-providers]', 'name,type');
    const payload = await jsonApiList('/api/ash/llm-providers', params, { signal });
    return (payload.data || [])
      .map((resource) => parseProviderOption(resource))
      .filter((provider): provider is ProviderOption => Boolean(provider));
  },
});

const providerOptions = computed(() => {
  const byId = new Map<number, ProviderOption>();
  for (const option of includedProviderOptions.value) byId.set(option.id, option);
  for (const option of providersQuery.data.value || []) byId.set(option.id, option);
  return Array.from(byId.values()).sort((a, b) => a.name.localeCompare(b.name) || a.id - b.id);
});

const selectedProviderType = computed(() => {
  if (!form.provider_id) return '';
  return providerOptions.value.find((provider) => provider.id === form.provider_id)?.type || '';
});

const providerMetadata = computed(() =>
  providerTypesQuery.data.value?.find((item) => item.type === selectedProviderType.value)
);
const audioInputSupported = computed(() => providerMetadata.value?.supports_audio_input === true);
const audioInputUnavailable = computed(() => Boolean(selectedProviderType.value) && !audioInputSupported.value);
const hostedWebSearchSupported = computed(() => providerMetadata.value?.supports_hosted_web_search === true);
const hostedWebSearchUnavailable = computed(() => Boolean(selectedProviderType.value) && !hostedWebSearchSupported.value);
const webSearchDisabled = computed(() => sharedReadonly.value || !hostedWebSearchSupported.value);

function mergeProviderOptions(options: ProviderOption[]) {
  const byId = new Map<number, ProviderOption>();

  for (const option of includedProviderOptions.value) byId.set(option.id, option);
  for (const option of options) byId.set(option.id, option);

  includedProviderOptions.value = Array.from(byId.values());
}

const providerModel = computed({
  get: () => (form.provider_id ? String(form.provider_id) : ''),
  set: (value: string) => {
    const providerId = value ? Number(value) : null;
    if (form.provider_id !== providerId) form.supports_audio_input = false;
    form.provider_id = providerId;
  },
});

const modelsQuery = useQuery<ProviderModelOption[]>({
  queryKey: computed(() =>
    serverStateKeys.reference('llm-provider-models', 'by-provider', { providerId: form.provider_id })
  ),
  enabled: computed(() => Boolean(form.provider_id)),
  queryFn: async ({ queryKey, signal }) => {
    const identity = queryKey[4] as { providerId?: unknown } | null;
    const providerId = toIntId(identity?.providerId as any);
    if (!providerId) return [];
    const payload = await api.get<{ models?: ProviderModelOption[] }>(
      `/api/bff/llm-providers/${providerId}/models`,
      { showErrorBanner: false, signal }
    );
    return normalizeModelOptions(Array.isArray(payload.models) ? payload.models : []);
  },
});

const modelOptions = computed(() => modelsQuery.data.value ?? []);
const modelsLoading = computed(() => modelsQuery.isPending.value && Boolean(form.provider_id));
const modelsError = computed(() => (modelsQuery.error.value ? 'Model list unavailable.' : null));

const modelOptionsById = computed(() => {
  const map = new Map<string, ProviderModelOption>();
  for (const option of modelOptions.value) map.set(option.id, option);
  return map;
});

const visibleModelOptions = computed(() => {
  const term = form.model_name.trim().toLowerCase();
  const options = !term
    ? modelOptions.value
    : modelOptions.value.filter((option) => {
        return option.id.toLowerCase().includes(term) || option.label.toLowerCase().includes(term);
      });

  return options.slice(0, 50).map((option) => option.id);
});

function normalizeModelOptions(models: ProviderModelOption[]) {
  const byId = new Map<string, ProviderModelOption>();

  for (const model of models) {
    const id = String(model.id || '').trim();
    if (!id) continue;
    const label = String(model.label || id).trim() || id;
    byId.set(id, {
      id,
      label,
      context_length:
        typeof model.context_length === 'number' && Number.isFinite(model.context_length)
          ? model.context_length
          : null,
      supports_image_input:
        typeof model.supports_image_input === 'boolean' ? model.supports_image_input : null,
      supports_audio_input:
        typeof model.supports_audio_input === 'boolean' ? model.supports_audio_input : null,
    });
  }

  return Array.from(byId.values());
}

function applySelectedModelMetadata(modelName: string) {
  const option = modelOptionsById.value.get(modelName.trim());
  form.supports_audio_input = audioInputSupported.value && option?.supports_audio_input === true;
  if (!option) return;

  if (typeof option.context_length === 'number' && Number.isFinite(option.context_length)) {
    form.context_length = option.context_length;
    errors.clearField('context_length');
  }

  if (typeof option.supports_image_input === 'boolean') {
    form.supports_image_input = option.supports_image_input;
  }
}

function setModelName(value: string) {
  form.model_name = value;
  errors.clearField('model_name');
  applySelectedModelMetadata(value);
}

const contextLengthModel = computed({
  get: () => (typeof form.context_length === 'number' ? form.context_length : undefined),
  set: (value: number | undefined) => {
    form.context_length = typeof value === 'number' && Number.isFinite(value) ? value : null;
  },
});

type ManualPricingField =
  | 'cold_input_price_per_million_tokens'
  | 'cached_input_price_per_million_tokens'
  | 'output_price_per_million_tokens';

const manualPricingError = ref<string | null>(null);

function manualPriceModel(field: ManualPricingField) {
  return computed<number | undefined>({
    get: () => (typeof form[field] === 'number' ? (form[field] ?? undefined) : undefined),
    set: (value) => {
      form[field] = typeof value === 'number' && Number.isFinite(value) ? value : null;
    },
  });
}

const coldInputPriceModel = manualPriceModel('cold_input_price_per_million_tokens');
const cachedInputPriceModel = manualPriceModel('cached_input_price_per_million_tokens');
const outputPriceModel = manualPriceModel('output_price_per_million_tokens');

function clearManualPricingError(field: ManualPricingField) {
  manualPricingError.value = null;
  errors.clearField(field);
}

function validateManualPricing() {
  const values = [
    form.cold_input_price_per_million_tokens,
    form.cached_input_price_per_million_tokens,
    form.output_price_per_million_tokens,
  ];

  if (values.every((value) => value === null)) {
    manualPricingError.value = null;
    return true;
  }

  if (values.some((value) => value === null)) {
    manualPricingError.value = 'Fill all three prices or leave all three empty.';
    return false;
  }

  if (values.some((value) => typeof value !== 'number' || !Number.isFinite(value) || value < 0)) {
    manualPricingError.value = 'Manual prices must be non-negative.';
    return false;
  }

  manualPricingError.value = null;
  return true;
}

const includedKnowledgeBlocks = ref<KnowledgeBlock[]>([]);

const knowledgeBlocksQuery = useQuery<KnowledgeBlock[]>({
  queryKey: serverStateKeys.reference('knowledge-blocks', 'configuration-editor'),
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams();
    params.set('sort', 'name');
    params.set('fields[knowledge-blocks]', 'name,version,token_count,image');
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

function applyConfigurationDocument(payload: JsonApiSingleResponse) {
  const includedIndex = createJsonApiIncludedIndex(payload.included);
  const root = payload.data;

  mergeProviderOptions(
    [parseProviderOption(relatedResource(root, 'provider', includedIndex))].filter(
      (provider): provider is ProviderOption => Boolean(provider)
    )
  );

  const tagBindingResources = relatedResources(root, 'tag_bindings', includedIndex);
  mergeConfigurationTags(
    tagBindingResources
      .map((resource) => parseConfigurationTagRow(relatedResource(resource, 'llm_configuration_tag', includedIndex)))
      .filter((tag): tag is ConfigurationTagRow => Boolean(tag))
  );
  resetTagBindingsToLoaded(
    tagBindingResources
      .map((resource) => parseConfigurationTagBindingRow(resource, includedIndex))
      .filter((binding): binding is ConfigurationTagBindingRow => Boolean(binding))
  );
  tagBindingsLoading.value = false;
  tagBindingsError.value = null;

  const knowledgeBlockBindingResources = relatedResources(root, 'knowledge_block_bindings', includedIndex);
  bindings.hydrate(
    knowledgeBlockBindingResources
      .map((resource) => parseKnowledgeBlockBindingItem(resource, includedIndex))
      .filter((item): item is NonNullable<ReturnType<typeof parseKnowledgeBlockBindingItem>> => Boolean(item))
  );
  mergeKnowledgeBlocks(
    knowledgeBlockBindingResources
      .map((resource) => parseKnowledgeBlockOption(relatedResource(resource, 'knowledge_block', includedIndex)))
      .filter((block): block is KnowledgeBlock => Boolean(block))
  );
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
const blockSelectionLabel = (selection?: 'top' | 'bottom') => (selection === 'top' ? 'Top' : 'Bottom');

const blockMetaText = (item: { block: number; sequence: number; selection?: 'top' | 'bottom' }) => {
  const version = (blockVersion(item.block) || '').trim();
  const placement = blockSelectionLabel(item.selection);
  return version ? `${placement} · order ${item.sequence} · ${version}` : `${placement} · order ${item.sequence}`;
};

const placementButtonText = (item: { selection?: 'top' | 'bottom' }) =>
  item.selection === 'top' ? '↑ Top' : '↓ Bottom';

const placementButtonLabel = (item: { selection?: 'top' | 'bottom' }) =>
  item.selection === 'top' ? 'Move block to bottom section' : 'Move block to top section';

const toggleBindingSelection = (bindingId: number) => {
  const current = bindings.draft.value.find((item) => item.id === bindingId);
  if (!current) return;
  bindings.setSelection(bindingId, current.selection === 'top' ? 'bottom' : 'top');
};

const pickerOpen = ref(false);
const pickerSelected = ref<number[]>([]);

watch(
  () => editor.idParam.value,
  () => {
    pickerOpen.value = false;
    pickerSelected.value = [];
    tagsPickerOpen.value = false;
  }
);

watch(
  () => editor.numericId.value,
  (configurationId) => {
    if (configurationId) return;
    bindings.hydrate([]);
    resetTagBindingsToDefault();
    tagBindingsLoading.value = false;
    tagBindingsError.value = null;
  },
  { immediate: true }
);

const openPicker = () => {
  pickerSelected.value = [];
  pickerOpen.value = true;
};

const addSelectedBlocks = (ids: number[]) => bindings.addBlocks(ids);

const openBlockEditor = (blockId: number) => {
  const ids = linkedBlockIds.value;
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

const openNewBlock = newBlockDraft.openNewBlock;

const parametersText = ref('{}\n');
const parametersError = ref<string | null>(null);

const resetParametersText = () => {
  parametersText.value = `${JSON.stringify(form.parameters || {}, null, 2)}\n`;
  parametersError.value = null;
};

const setParametersText = (value: string) => {
  parametersText.value = value;
  handleParametersInput(value);
};

const handleParametersInput = (value = parametersText.value) => {
  const text = value || '';
  try {
    const parsed = JSON.parse(text);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      parametersError.value = 'Parameters must be a JSON object.';
      return;
    }
    form.parameters = parsed;
    parametersError.value = null;
  } catch (e) {
    parametersError.value = e instanceof Error ? e.message : 'Invalid JSON.';
  }
};

const saveWithValidation = async () => {
  if (parametersError.value) {
    alert('Fix JSON errors before saving.');
    return;
  }
  if (!validateManualPricing()) return;
  await save();
  resetParametersText();
};

watch(
  () => editor.loading.value,
  (isLoading, wasLoading) => {
    if (!wasLoading || isLoading) return;
    manualPricingError.value = null;
    resetParametersText();
  }
);

const shareModalOpen = ref(false);
const shareSaving = ref(false);
const shareGroups = ref<Group[]>([]);
const sharedGroupIds = ref<number[]>([]);

const shareGroupsQuery = useQuery<Group[]>({
  queryKey: serverStateKeys.reference('user-groups', 'share-picker'),
  queryFn: async ({ signal }) => {
    const payload = await api.get<{ groups: Group[] }>('/api/bff/me/groups', { signal });
    return Array.isArray(payload.groups) ? payload.groups : [];
  },
});

type ConfigurationShareState = { group_ids?: number[] };
const configurationSharesQueryKey = computed(() =>
  serverStateKeys.detail(
    'llm-configuration-shares',
    editor.numericId.value ?? 'new',
    'share-modal'
  )
);
const configurationSharesQuery = useQuery<ConfigurationShareState>({
  queryKey: configurationSharesQueryKey,
  enabled: computed(
    () =>
      !isNew.value &&
      !sharedReadonly.value &&
      !editor.deleting.value &&
      editor.numericId.value != null
  ),
  queryFn: ({ queryKey, signal }) => {
    const configurationId = toIntId(String(queryKey[3] ?? ''));
    if (!configurationId) throw new Error('Invalid configuration id.');
    return api.get<ConfigurationShareState>(
      `/api/bff/llm-configurations/${configurationId}/shares`,
      { signal }
    );
  },
});
const hasOutgoingShares = computed(() => {
  const groupIds = configurationSharesQuery.data.value?.group_ids;
  return Array.isArray(groupIds) ? groupIds.length > 0 : form.shared_outgoing;
});
const shareLoading = computed(
  () => shareGroupsQuery.isFetching.value || configurationSharesQuery.isFetching.value
);

async function loadShareContext() {
  if (isNew.value || sharedReadonly.value || editor.numericId.value == null) return;

  const requestedId = editor.numericId.value;
  try {
    const [groupsResult, sharesResult] = await Promise.all([
      shareGroupsQuery.refetch({ cancelRefetch: true }),
      configurationSharesQuery.refetch({ cancelRefetch: true }),
    ]);
    if (editor.numericId.value !== requestedId) return;
    if (groupsResult.error) throw groupsResult.error;
    if (sharesResult.error) throw sharesResult.error;

    shareGroups.value = groupsResult.data || [];
    sharedGroupIds.value = Array.isArray(sharesResult.data?.group_ids)
      ? sharesResult.data.group_ids.filter((id): id is number => typeof id === 'number')
      : [];
  } catch (error) {
    console.error(error);
    alert(error instanceof Error ? error.message : 'Failed to load sharing settings.');
  }
}

async function openShareModal() {
  await loadShareContext();
  shareModalOpen.value = true;
}

async function saveSharing(groupIds: number[]) {
  if (editor.numericId.value == null) return;

  shareSaving.value = true;
  try {
    const response = await api.put<ConfigurationShareState>(
      `/api/bff/llm-configurations/${editor.numericId.value}/shares`,
      { group_ids: groupIds }
    );

    sharedGroupIds.value = Array.isArray(response.group_ids)
      ? response.group_ids.filter((id): id is number => typeof id === 'number')
      : [];
    serverStateQueryClient.setQueryData(configurationSharesQueryKey.value, response);
    shareModalOpen.value = false;
  } catch (error) {
    console.error(error);
    alert(error instanceof Error ? error.message : 'Failed to save sharing settings.');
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

.kb-placement-toggle {
  white-space: nowrap;
}

.small-text {
  margin-top: 4px;
  font-size: 0.85rem;
}
</style>
