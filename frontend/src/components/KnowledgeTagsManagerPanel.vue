<template>
  <section class="card stack catalog-tags-card knowledge-tags-panel">
    <div class="knowledge-tags-panel__header">
      <strong>{{ title }}</strong>
      <div class="knowledge-tags-panel__header-actions">
        <button
          type="button"
          class="icon-button knowledge-tags-panel__add-button"
          :class="{ active: editorMode === 'create-root' }"
          :aria-pressed="editorMode === 'create-root'"
          :disabled="mutationLoading"
          aria-label="Add root tag"
          title="Add root tag"
          @click="startCreateRoot"
        >
          <SvgIcon name="plus" :size="15" />
        </button>
        <button type="button" class="link" :disabled="!hasActiveFilter || mutationLoading" @click="emit('clear-filter')">
          Clear
        </button>
        <slot name="header-extra"></slot>
      </div>
    </div>

    <div class="knowledge-tags-panel__filter">
      <input
        v-model="tagFilter"
        type="search"
        class="full"
        placeholder="Filter tags"
        aria-label="Filter tags"
      />
      <SearchClearButton v-if="tagFilter" @click="tagFilter = ''" />
    </div>

    <TagInlineForm
      v-if="editorMode"
      ref="editorFormRef"
      v-model="editorName"
      v-model:parent-id="editorParentId"
      :mode="editorFormMode"
      :placeholder="editorPlaceholder"
      :aria-label="editorAriaLabel"
      :context-prefix="editorContextPrefix"
      :context-icon="editorContextIcon"
      :context-value="editorContextValue"
      :show-parent-select="editorMode === 'edit'"
      :parent-options="editParentOptions"
      :loading="mutationLoading"
      :error="editorError"
      @update:model-value="editorError = null"
      @update:parent-id="editorError = null"
      @submit="submitEditor"
      @cancel="cancelEditor"
    />

    <p v-if="tagsLoading" class="muted">Loading…</p>
    <p v-else-if="tagsError" class="error-text">{{ tagsError }}</p>
    <KnowledgeTagsTree
      v-else
      :tags="visibleTags"
      :selectedId="selectedId"
      :showNoTagsOption="showTreeNoTagsOption"
      :noTagsSelected="noTagsSelected"
      :noTagsLabel="noTagsLabel"
      :storageKey="storageKey"
      :defaultExpandDepth="defaultExpandDepth"
      :expandAll="hasTagFilter"
      :showItemActions="true"
      :actionsDisabled="mutationLoading"
      @select="emit('select', $event)"
      @select-no-tags="emit('select-no-tags')"
      @edit="startEdit"
      @add-child="startCreateChild"
      @delete="deleteTag"
    />

    <p v-if="visibleTagsEmptyState" class="muted">{{ visibleTagsEmptyState }}</p>
  </section>
</template>

<script setup lang="ts">
import { computed, nextTick, ref } from 'vue';
import { useQuery } from '@tanstack/vue-query';
import KnowledgeTagsTree, { type KnowledgeTagTreeItem } from '@/components/KnowledgeTagsTree.vue';
import SvgIcon from '@/components/icons/SvgIcon.vue';
import TagInlineForm, { type TagParentOption } from '@/components/TagInlineForm.vue';
import {
  fieldErrorsFromJsonApiErrors,
  formErrorsFromJsonApiErrors,
  getJsonApiErrors,
  jsonApiCreate,
  jsonApiDelete,
  jsonApiList,
  jsonApiUpdate,
  relationshipId,
  toIntId,
  type JsonApiResource,
} from '@/api/jsonApi';
import { serverStateKeys } from '@/features/serverState/queryClient';
import SearchClearButton from '@/components/SearchClearButton.vue';

type TagEditorMode = 'create-root' | 'create-child' | 'edit';

const props = withDefaults(
  defineProps<{
    title?: string;
    selectedId?: number | null;
    noTagsSelected?: boolean;
    hasActiveFilter?: boolean;
    showNoTagsOption?: boolean;
    noTagsLabel?: string;
    storageKey?: string;
    defaultExpandDepth?: number;
  }>(),
  {
    title: 'Tags',
    selectedId: null,
    noTagsSelected: false,
    hasActiveFilter: false,
    showNoTagsOption: true,
    noTagsLabel: 'No tags',
    storageKey: 'ic.knowledge_tags.tree.open_state.v3',
    defaultExpandDepth: 1,
  }
);

const emit = defineEmits<{
  (e: 'select', id: number): void;
  (e: 'select-no-tags'): void;
  (e: 'clear-filter'): void;
}>();

const tagsQuery = useQuery<KnowledgeTagTreeItem[]>({
  queryKey: serverStateKeys.reference('knowledge-tags', 'tree'),
  queryFn: ({ signal }) => fetchTags(signal),
});

const tags = computed(() => tagsQuery.data.value ?? []);
const tagMutationError = ref<string | null>(null);
const tagsLoading = computed(() => tagsQuery.isPending.value);
const tagsError = computed(() => {
  if (tagMutationError.value) return tagMutationError.value;
  if (tagsQuery.data.value || !tagsQuery.error.value) return null;
  return tagsQuery.error.value instanceof Error ? tagsQuery.error.value.message : 'Failed to load tags.';
});
const mutationLoading = ref(false);
const tagFilter = ref('');

const editorMode = ref<TagEditorMode | null>(null);
const editorTagId = ref<number | null>(null);
const editorName = ref('');
const editorParentId = ref<number | ''>('');
const editorError = ref<string | null>(null);
const editorFormRef = ref<InstanceType<typeof TagInlineForm> | null>(null);

function normalizeTagFilter(value: string) {
  return value.trim().toLowerCase();
}

function parseTagRow(resource: JsonApiResource): KnowledgeTagTreeItem | null {
  const id = toIntId(resource.id);
  if (!id) return null;

  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const parentId =
    (typeof attrs.parent_id === 'number' ? attrs.parent_id : toIntId(attrs.parent_id as string | number | null)) ??
    relationshipId(resource, 'parent');

  return {
    id,
    name: String(attrs.name || '').trim(),
    full_name: String(attrs.full_name || '').trim(),
    parent_id: parentId ?? null,
  };
}

function describeMutationError(error: unknown, fallbackMessage: string) {
  const jsonApiErrors = getJsonApiErrors(error);
  if (jsonApiErrors?.length) {
    const fieldErrors = fieldErrorsFromJsonApiErrors(jsonApiErrors);

    for (const field of ['name', 'parent_id']) {
      const messages = fieldErrors[field];
      if (messages?.length) return messages.join(' ');
    }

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

const hasTagFilter = computed(() => normalizeTagFilter(tagFilter.value).length > 0);
const tagById = computed(() => {
  const map = new Map<number, KnowledgeTagTreeItem>();
  for (const tag of tags.value) map.set(tag.id, tag);
  return map;
});
const childrenByParent = computed(() => {
  const map = new Map<number | null, KnowledgeTagTreeItem[]>();

  for (const tag of tags.value) {
    const parentId = tag.parent_id ?? null;
    const children = map.get(parentId) || [];
    children.push(tag);
    map.set(parentId, children);
  }

  return map;
});

function sortTagsByPath(list: KnowledgeTagTreeItem[]) {
  return [...list].sort((a, b) => {
    const left = (a.full_name || a.name || '').toLowerCase();
    const right = (b.full_name || b.name || '').toLowerCase();
    return left.localeCompare(right) || a.id - b.id;
  });
}

function collectAncestorIds(tagId: number, byId: Map<number, KnowledgeTagTreeItem>, out: Set<number>) {
  const visited = new Set<number>();
  let current = byId.get(tagId) || null;

  while (current?.parent_id) {
    const parentId = current.parent_id;
    if (!parentId || visited.has(parentId)) break;
    visited.add(parentId);
    out.add(parentId);
    current = byId.get(parentId) || null;
  }
}

function collectDescendantIds(tagId: number, byParent: Map<number | null, KnowledgeTagTreeItem[]>, out: Set<number>) {
  const stack = [tagId];
  const visited = new Set<number>();

  while (stack.length) {
    const currentId = stack.pop();
    if (!currentId) continue;
    const children = byParent.get(currentId) || [];

    for (const child of children) {
      if (visited.has(child.id)) continue;
      visited.add(child.id);
      out.add(child.id);
      stack.push(child.id);
    }
  }
}

function descendantIdSet(tagId: number) {
  const out = new Set<number>();
  collectDescendantIds(tagId, childrenByParent.value, out);
  return out;
}

const visibleTags = computed(() => {
  const filter = normalizeTagFilter(tagFilter.value);
  if (!filter) return tags.value;

  const visibleIds = new Set<number>();
  const byId = tagById.value;
  const byParent = childrenByParent.value;

  for (const tag of tags.value) {
    const haystack = `${tag.name} ${tag.full_name}`.toLowerCase();
    if (!haystack.includes(filter)) continue;

    visibleIds.add(tag.id);
    collectAncestorIds(tag.id, byId, visibleIds);
    collectDescendantIds(tag.id, byParent, visibleIds);
  }

  return tags.value.filter((tag) => visibleIds.has(tag.id));
});

const showTreeNoTagsOption = computed(() => props.showNoTagsOption && !hasTagFilter.value);
const visibleTagsEmptyState = computed(() => {
  if (tagsLoading.value || tagsError.value) return '';
  if (hasTagFilter.value) return visibleTags.value.length ? '' : 'No tags match the current filter.';
  return tags.value.length ? '' : 'No tags.';
});
const editParentOptions = computed<TagParentOption[]>(() => {
  if (editorMode.value !== 'edit') return [];
  const tag = currentEditorTag.value;
  if (!tag) return [];

  const descendants = descendantIdSet(tag.id);
  return sortTagsByPath(tags.value.filter((item) => item.id !== tag.id && !descendants.has(item.id))).map((item) => ({
    id: item.id,
    label: item.full_name || item.name || `Tag #${item.id}`,
  }));
});

const editorFormMode = computed<'create' | 'edit'>(() => (editorMode.value === 'edit' ? 'edit' : 'create'));
const editorPlaceholder = computed(() => {
  if (editorMode.value === 'create-child') return 'Child tag';
  if (editorMode.value === 'edit') return 'Tag name';
  return 'New tag';
});
const editorAriaLabel = computed(() => {
  if (editorMode.value === 'create-child') return 'Add child tag';
  if (editorMode.value === 'edit') return 'Edit tag';
  return 'New tag';
});
const editorContextPrefix = computed(() => (editorMode.value === 'create-child' ? 'Parent' : null));
const editorContextIcon = computed(() => (editorMode.value === 'edit' ? 'edit' : null));
const editorContextValue = computed(() => {
  if (editorMode.value !== 'create-child' && editorMode.value !== 'edit') return null;
  const tag = currentEditorTag.value;
  if (!tag) return null;
  return tag.full_name || tag.name || null;
});

async function focusEditorInput() {
  await nextTick();
  editorFormRef.value?.focus();
}

function resetEditor() {
  editorMode.value = null;
  editorTagId.value = null;
  editorName.value = '';
  editorParentId.value = '';
  editorError.value = null;
}

function cancelEditor() {
  if (mutationLoading.value) return;
  resetEditor();
}

function startCreateRoot() {
  if (editorMode.value === 'create-root') {
    if (!editorName.value.trim()) {
      resetEditor();
      return;
    }

    void focusEditorInput();
    return;
  }

  editorMode.value = 'create-root';
  editorTagId.value = null;
  editorName.value = '';
  editorParentId.value = '';
  editorError.value = null;
  void focusEditorInput();
}

function startEdit(tagId: number) {
  const tag = tags.value.find((row) => row.id === tagId);
  if (!tag) return;

  editorMode.value = 'edit';
  editorTagId.value = tagId;
  editorName.value = tag.name || '';
  editorParentId.value = tag.parent_id ?? '';
  editorError.value = null;
  void focusEditorInput();
}

function startCreateChild(tagId: number) {
  const tag = tags.value.find((row) => row.id === tagId);
  if (!tag) return;

  editorMode.value = 'create-child';
  editorTagId.value = tagId;
  editorName.value = '';
  editorParentId.value = '';
  editorError.value = null;
  void focusEditorInput();
}

async function fetchTags(signal?: AbortSignal) {
  const params = new URLSearchParams();
  params.set('sort', 'full_name');
  const payload = await jsonApiList('/api/ash/knowledge-tags', params, { signal });
  return (payload.data || []).map(parseTagRow).filter((tag): tag is KnowledgeTagTreeItem => Boolean(tag));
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
  tagMutationError.value = null;

  try {
    if (editorMode.value === 'create-root') {
      await jsonApiCreate('/api/ash/knowledge-tags', 'knowledge-tags', {
        name,
        parent_id: null,
      });
    } else if (editorMode.value === 'create-child') {
      if (!editorTagId.value) throw new Error('Parent tag not found.');

      await jsonApiCreate('/api/ash/knowledge-tags', 'knowledge-tags', {
        name,
        parent_id: editorTagId.value,
      });
    } else if (editorMode.value === 'edit') {
      const tag = currentEditorTag.value;
      if (!tag) throw new Error('Tag not found.');

      const parentId = editorParentId.value === '' ? null : Number(editorParentId.value);
      await jsonApiUpdate('/api/ash/knowledge-tags', 'knowledge-tags', tag.id, {
        name,
        parent_id: parentId,
      });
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
  const label = tag?.full_name || tag?.name || `Tag #${tagId}`;
  if (!window.confirm(`Delete tag "${label}"?`)) return;

  mutationLoading.value = true;
  editorError.value = null;
  tagMutationError.value = null;

  try {
    const shouldClearFilter = props.selectedId === tagId;

    await jsonApiDelete('/api/ash/knowledge-tags', tagId);

    if (editorTagId.value === tagId) resetEditor();

    if (shouldClearFilter) {
      emit('clear-filter');
    }
  } catch (error) {
    console.error(error);
    tagMutationError.value = describeMutationError(error, 'Failed to delete tag.');
  } finally {
    mutationLoading.value = false;
  }
}
</script>

<style scoped>
.knowledge-tags-panel {
  gap: 10px;
}

.knowledge-tags-panel__header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}

.knowledge-tags-panel__header-actions {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  flex-wrap: nowrap;
}

.knowledge-tags-panel__filter {
  display: flex;
  align-items: center;
  gap: 8px;
}

.knowledge-tags-panel__add-button {
  width: 30px;
  min-width: 30px;
  height: 30px;
  border-radius: 8px;
}

.knowledge-tags-panel__add-button.active {
  background: var(--color-info-bg);
  border-color: var(--color-info-border-strong);
  color: var(--color-info-text);
}
</style>
