<template>
  <section class="card stack llm-config-tags-panel">
    <div class="llm-config-tags-panel__header">
      <button
        v-if="collapsible"
        type="button"
        class="llm-config-tags-panel__section-toggle"
        :aria-expanded="expanded"
        :aria-label="expanded ? 'Collapse section' : 'Expand section'"
        :title="expanded ? 'Collapse section' : 'Expand section'"
        @click="emit('update:expanded', !expanded)"
      >
        <SvgIcon name="chevron-right" class="llm-config-tags-panel__section-toggle-icon" />
        <strong>{{ title }}</strong>
      </button>
      <strong v-else>{{ title }}</strong>
      <div class="llm-config-tags-panel__header-actions">
        <button
          type="button"
          class="icon-button llm-config-tags-panel__add-button"
          :class="{ active: editorMode === 'create' && (!collapsible || expanded) }"
          :aria-pressed="editorMode === 'create' && (!collapsible || expanded)"
          :disabled="mutationLoading"
          aria-label="Add tag"
          title="Add tag"
          @click="startCreate"
        >
          <SvgIcon name="plus" :size="15" />
        </button>
        <button type="button" class="link" :disabled="!hasActiveFilter || mutationLoading" @click="emit('clear-filter')">
          Clear
        </button>
        <slot name="header-extra"></slot>
      </div>
    </div>

    <template v-if="!collapsible || expanded">
      <TagInlineForm
        v-if="editorMode"
        ref="editorFormRef"
        v-model="editorName"
        :mode="editorFormMode"
        :placeholder="editorPlaceholder"
        :aria-label="editorAriaLabel"
        :context-icon="editorContextIcon"
        :context-value="editorContextValue"
        :loading="mutationLoading"
        :error="editorError"
        @update:model-value="editorError = null"
        @submit="submitEditor"
        @cancel="cancelEditor"
      />

      <p v-if="tagsLoading" class="muted">Loading…</p>
      <p v-else-if="tagsError" class="error-text">{{ tagsError }}</p>
      <LlmConfigurationTagsList
        v-else
        :tags="tags"
        :selectedId="selectedId"
        :showNoTagsOption="showNoTagsOption"
        :noTagsSelected="noTagsSelected"
        :noTagsLabel="noTagsLabel"
        :showItemActions="true"
        :actionsDisabled="mutationLoading"
        @select="emit('select', $event)"
        @select-no-tags="emit('select-no-tags')"
        @edit="startEdit"
        @delete="deleteTag"
      />

      <p v-if="!tagsLoading && !tagsError && !tags.length" class="muted">No tags.</p>
    </template>
  </section>
</template>

<script setup lang="ts">
import { computed, nextTick, ref } from 'vue';
import { useQuery } from '@tanstack/vue-query';
import LlmConfigurationTagsList, { type LlmConfigurationTagListItem } from '@/components/LlmConfigurationTagsList.vue';
import SvgIcon from '@/components/icons/SvgIcon.vue';
import TagInlineForm from '@/components/TagInlineForm.vue';
import {
  fieldErrorsFromJsonApiErrors,
  formErrorsFromJsonApiErrors,
  getJsonApiErrors,
  jsonApiCreate,
  jsonApiDelete,
  jsonApiList,
  jsonApiUpdate,
  toIntId,
  type JsonApiResource,
} from '@/api/jsonApi';
import { serverStateKeys } from '@/features/serverState/queryClient';

type TagEditorMode = 'create' | 'edit';

const props = withDefaults(
  defineProps<{
    title?: string;
    selectedId?: number | null;
    noTagsSelected?: boolean;
    hasActiveFilter?: boolean;
    showNoTagsOption?: boolean;
    noTagsLabel?: string;
    collapsible?: boolean;
    expanded?: boolean;
  }>(),
  {
    title: 'Tags',
    selectedId: null,
    noTagsSelected: false,
    hasActiveFilter: false,
    showNoTagsOption: true,
    noTagsLabel: 'No tags',
    collapsible: false,
    expanded: true,
  }
);

const emit = defineEmits<{
  (e: 'select', id: number): void;
  (e: 'select-no-tags'): void;
  (e: 'clear-filter'): void;
  (e: 'update:expanded', value: boolean): void;
}>();

const mutationError = ref<string | null>(null);
const mutationLoading = ref(false);

const editorMode = ref<TagEditorMode | null>(null);
const editorTagId = ref<number | null>(null);
const editorName = ref('');
const editorError = ref<string | null>(null);
const editorFormRef = ref<InstanceType<typeof TagInlineForm> | null>(null);

function parseTagRow(resource: JsonApiResource): LlmConfigurationTagListItem | null {
  const id = toIntId(resource.id);
  if (!id) return null;

  const attrs = (resource.attributes || {}) as Record<string, unknown>;

  return {
    id,
    name: String(attrs.name || '').trim(),
  };
}

const tagsQuery = useQuery<LlmConfigurationTagListItem[]>({
  queryKey: serverStateKeys.reference('llm-configuration-tags', 'editable-list'),
  queryFn: async ({ signal }) => {
    const params = new URLSearchParams();
    params.set('sort', 'name');
    params.set('editable_only', 'true');
    params.set('fields[llm-configuration-tags]', 'name');
    const payload = await jsonApiList('/api/ash/llm-configuration-tags', params, { signal });
    return (payload.data || [])
      .map(parseTagRow)
      .filter((tag): tag is LlmConfigurationTagListItem => Boolean(tag));
  },
});

const tags = computed(() => tagsQuery.data.value ?? []);
const tagsLoading = computed(() => tagsQuery.isPending.value);
const tagsError = computed(() => {
  if (mutationError.value) return mutationError.value;
  if (tagsQuery.data.value || !tagsQuery.error.value) return null;
  return tagsQuery.error.value instanceof Error ? tagsQuery.error.value.message : 'Failed to load tags.';
});

function describeMutationError(error: unknown, fallbackMessage: string) {
  const jsonApiErrors = getJsonApiErrors(error);
  if (jsonApiErrors?.length) {
    const fieldErrors = fieldErrorsFromJsonApiErrors(jsonApiErrors);
    const nameErrors = fieldErrors.name;
    if (nameErrors?.length) return nameErrors.join(' ');

    const formErrors = formErrorsFromJsonApiErrors(jsonApiErrors);
    if (formErrors.length) return formErrors.join(' ');
  }

  return error instanceof Error ? error.message : fallbackMessage;
}

const currentEditorTag = computed(() => {
  const id = editorTagId.value;
  if (!id) return null;
  return tags.value.find((tag) => tag.id === id) || null;
});

const editorFormMode = computed<'create' | 'edit'>(() => (editorMode.value === 'edit' ? 'edit' : 'create'));
const editorPlaceholder = computed(() => (editorMode.value === 'edit' ? 'Tag name' : 'New tag'));
const editorAriaLabel = computed(() => (editorMode.value === 'edit' ? 'Edit tag' : 'New tag'));
const editorContextIcon = computed(() => (editorMode.value === 'edit' ? 'edit' : null));
const editorContextValue = computed(() => (editorMode.value === 'edit' ? currentEditorTag.value?.name || null : null));

async function focusEditorInput() {
  await nextTick();
  editorFormRef.value?.focus();
}

function resetEditor() {
  editorMode.value = null;
  editorTagId.value = null;
  editorName.value = '';
  editorError.value = null;
}

function cancelEditor() {
  if (mutationLoading.value) return;
  resetEditor();
}

function startCreate() {
  const wasCollapsed = props.collapsible && !props.expanded;
  if (wasCollapsed) emit('update:expanded', true);

  if (!wasCollapsed && editorMode.value === 'create') {
    if (!editorName.value.trim()) {
      resetEditor();
      return;
    }

    void focusEditorInput();
    return;
  }

  editorMode.value = 'create';
  editorTagId.value = null;
  editorName.value = '';
  editorError.value = null;
  void focusEditorInput();
}

function startEdit(tagId: number) {
  const tag = tags.value.find((row) => row.id === tagId);
  if (!tag) return;

  if (props.collapsible && !props.expanded) emit('update:expanded', true);
  editorMode.value = 'edit';
  editorTagId.value = tagId;
  editorName.value = tag.name || '';
  editorError.value = null;
  void focusEditorInput();
}

async function submitEditor() {
  if (!editorMode.value) return;

  const name = editorName.value.trim();
  if (!name) {
    editorError.value = 'Name is required.';
    return;
  }

  mutationLoading.value = true;
  editorError.value = null;
  mutationError.value = null;

  try {
    if (editorMode.value === 'create') {
      await jsonApiCreate('/api/ash/llm-configuration-tags', 'llm-configuration-tags', { name });
    } else {
      const tag = currentEditorTag.value;
      if (!tag) throw new Error('Tag not found.');
      await jsonApiUpdate('/api/ash/llm-configuration-tags', 'llm-configuration-tags', tag.id, { name });
    }

    resetEditor();
  } catch (error) {
    console.error(error);
    editorError.value = describeMutationError(error, 'Failed to save tag.');
  } finally {
    mutationLoading.value = false;
  }
}

async function deleteTag(tagId: number) {
  const tag = tags.value.find((row) => row.id === tagId);
  const label = tag?.name || `Tag #${tagId}`;
  if (!window.confirm(`Delete tag "${label}"?`)) return;

  mutationLoading.value = true;
  editorError.value = null;
  mutationError.value = null;

  try {
    const shouldClearFilter = props.selectedId === tagId;
    await jsonApiDelete('/api/ash/llm-configuration-tags', tagId);

    if (editorTagId.value === tagId) resetEditor();


    if (shouldClearFilter) emit('clear-filter');
  } catch (error) {
    console.error(error);
    mutationError.value = describeMutationError(error, 'Failed to delete tag.');
  } finally {
    mutationLoading.value = false;
  }
}
</script>

<style scoped>
.llm-config-tags-panel {
  gap: 10px;
}

.llm-config-tags-panel__header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.llm-config-tags-panel__header-actions {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  flex-wrap: nowrap;
}

.llm-config-tags-panel__section-toggle {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  min-width: 0;
  padding: 0;
  border: 0;
  background: transparent;
  color: inherit;
  text-align: left;
}

button.llm-config-tags-panel__section-toggle:hover:not(:disabled),
button.llm-config-tags-panel__section-toggle:focus-visible {
  background: transparent;
  color: var(--color-primary);
}

.llm-config-tags-panel__section-toggle-icon {
  transition: transform 120ms ease;
}

.llm-config-tags-panel__section-toggle[aria-expanded='true'] .llm-config-tags-panel__section-toggle-icon {
  transform: rotate(90deg);
}

.llm-config-tags-panel__add-button {
  width: 30px;
  min-width: 30px;
  height: 30px;
  border-radius: 8px;
}

.llm-config-tags-panel__add-button.active {
  background: var(--color-info-bg);
  border-color: var(--color-info-border-strong);
  color: var(--color-info-text);
}
</style>
