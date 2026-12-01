<template>
  <div class="stack">
    <CrudHeader
      title="Knowledge Block"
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
          :shared="sharing.hasOutgoingShares.value"
          :disabled="disabled"
          @click="sharing.openModal"
        />
      </template>
    </CrudHeader>

    <p v-if="loadError" class="error-text">{{ loadError }}</p>
    <RemoteUpdateNotice
      v-if="remoteUpdateAvailable"
      @reload="reloadRemoteDocument"
      @keep-editing="keepEditingRemoteDocument"
    />
    <KnowledgeBlockReadonlyBanner v-if="sharedReadonly" />

    <fieldset class="stack" :disabled="loading || busy || Boolean(loadError)">
      <fieldset class="stack" :disabled="sharedReadonly">
        <KnowledgeBlockMainFields
          v-model:name="form.name"
          v-model:version="form.version"
          :form-errors="formErrors"
          :name-error="nameError"
          :version-error="versionError"
          @clear-field="clearField"
        />
      </fieldset>

      <div class="card stack">
        <KnowledgeBlockTabsNav
          v-model="blockTab"
          :tags-count="tagsTabCount"
          :files-count="filesTabCount"
          :secrets-count="secretsTabCount"
        />

        <fieldset :disabled="sharedReadonly">
          <KnowledgeBlockCodeEditor
            v-if="blockTab === 'code'"
            ref="codeEditorRef"
            v-model:content="form.content"
            :content-error="contentError"
            :readonly="loading || busy || Boolean(loadError) || sharedReadonly"
            @clear-content-error="errors.clearField('content')"
          />

          <KnowledgeBlockTagsSection
            v-else-if="blockTab === 'tags'"
            v-model:modal-open="tagModalOpen"
            :attached-tags="attachedTags"
            :attached-tag-ids="attachedTagIds"
            :all-tags="allTags"
            :all-tags-loading="allTagsLoading"
            :all-tags-error="allTagsError"
            :loading="tagBindingsLoading"
            :error="tagBindingsError"
            :dirty="tagsDirty"
            :saving="saving"
            @open-picker="openTagModal"
            @toggle-tag="toggleTag"
            @remove-tag="removeTag"
          />

          <KnowledgeBlockFilesSection
            v-else-if="blockTab === 'files'"
            :attachments="fileAttachments"
            :loading="filesLoading"
            :error="filesError"
            :dirty="filesDirty"
            :saving="saving"
            :shared-readonly="sharedReadonly"
            :action-disabled="filesActionDisabled"
            :is-new="isNew"
            @add-files="handleFilesSelected"
            @remove-file="removeAttachment"
            @set-enabled="toggleAttachmentEnabled"
          />

          <ManagedSecretsSection
            v-else-if="blockTab === 'secrets'"
            :secrets="managedSecretAttachments"
            :loading="managedSecretsLoading"
            :load-error="managedSecretsError"
            :dirty="managedSecretsDirty"
            :readonly="sharedReadonly"
            @update:secrets="replaceManagedSecrets"
          />

          <KnowledgeBlockDetailsSection
            v-else
            v-model:image="form.image"
            :name="form.name"
            :is-new="isNew"
            :saving="saving"
            :block-id="numericId"
            :external-id="form.external_id"
            :token-count="form.token_count"
          />
        </fieldset>
      </div>
    </fieldset>

    <ShareWithGroupsModal
      v-model:open="sharing.modalOpen.value"
      title="Share knowledge block"
      :groups="sharing.groups.value"
      :selectedGroupIds="sharing.selectedGroupIds.value"
      :loading="sharing.loading.value"
      :saving="sharing.saving.value"
      @save="sharing.save"
    />
  </div>

</template>

<script setup lang="ts">
import { computed, defineAsyncComponent, h, ref, toRef, watch } from 'vue';
import { useRoute } from 'vue-router';

import { getApiErrorMessage } from '@/api/client';
import {
  jsonApiCreate,
  jsonApiList,
  toIntId,
  type JsonApiResource,
} from '@/api/jsonApi';
import { LOADING_NOTICE_DELAY_MS } from '@/features/app/delayedVisibility';
import CrudHeader from '@/components/CrudHeader.vue';
import RemoteUpdateNotice from '@/components/RemoteUpdateNotice.vue';
import ShareToolbarButton from '@/components/ShareToolbarButton.vue';
import ShareWithGroupsModal from '@/components/ShareWithGroupsModal.vue';
import KnowledgeBlockDetailsSection from '@/features/catalogs/components/knowledge-block/KnowledgeBlockDetailsSection.vue';
import KnowledgeBlockFilesSection from '@/features/catalogs/components/knowledge-block/KnowledgeBlockFilesSection.vue';
import ManagedSecretsSection from '@/features/catalogs/components/secrets/ManagedSecretsSection.vue';
import KnowledgeBlockMainFields from '@/features/catalogs/components/knowledge-block/KnowledgeBlockMainFields.vue';
import KnowledgeBlockReadonlyBanner from '@/features/catalogs/components/knowledge-block/KnowledgeBlockReadonlyBanner.vue';
import KnowledgeBlockTabsNav from '@/features/catalogs/components/knowledge-block/KnowledgeBlockTabsNav.vue';
import KnowledgeBlockTagsSection from '@/features/catalogs/components/knowledge-block/KnowledgeBlockTagsSection.vue';
import type {
  KnowledgeBlockCodeEditorExpose,
  KnowledgeBlockTab,
} from '@/features/catalogs/components/knowledge-block/types';
import { useLocalTextDraft } from '@/features/app/useLocalTextDraft';
import { useCrudEditor } from '@/features/catalogs/model/useCrudEditor';
import { useEditorTabState } from '@/features/catalogs/model/useEditorUiState';
import {
  useKnowledgeBlockFileBindingsDraft,
  type KnowledgeBlockFileDraftItem,
} from '@/features/catalogs/model/useKnowledgeBlockFileBindingsDraft';
import { useKnowledgeBlockTagsDraft } from '@/features/catalogs/model/useKnowledgeBlockTagsDraft';
import { useManagedSecretsState } from '@/features/catalogs/model/useManagedSecretsState';
import { useResourceGroupSharing } from '@/features/catalogs/model/useResourceGroupSharing';
import { useUnsavedChangesGuard } from '@/features/catalogs/model/useUnsavedChangesGuard';
import { parseImageAsset } from '@/features/media/image';
import { translate } from '@/i18n';
import type { ImageAsset } from '@/types/api';

const KnowledgeBlockCodeEditor = defineAsyncComponent({
  loader: () => import('@/features/catalogs/components/knowledge-block/KnowledgeBlockCodeEditor.vue'),
  delay: LOADING_NOTICE_DELAY_MS,
  loadingComponent: {
    setup: () => () =>
      h('div', { class: 'muted knowledge-block-code-editor-loading', 'aria-live': 'polite' }, 'Loading editor…'),
  },
});

type KnowledgeBlockForm = {
  name: string;
  version: string;
  content: string;
  image: ImageAsset | null;
  external_id: string | null;
  token_count: number | null;
  can_edit: boolean;
  shared_incoming: boolean;
  shared_outgoing: boolean;
  created_at: string | null;
  updated_at: string | null;
};

type LinkSpec = {
  basePath: string;
  joinType: string;
  ownerIdAttr: string;
  ownerId: number;
};

const KNOWLEDGE_BLOCK_DOCUMENT_INCLUDE = 'tag_bindings.knowledge_tag';

const route = useRoute();
const routeIdParam = computed(() => route.params.id as string | undefined);
const routeIsNew = computed(() => !routeIdParam.value || routeIdParam.value === 'new');
const defaultTagId = computed(() => toIntId(route.query.defaultTagId as any));
const tagsDraft = useKnowledgeBlockTagsDraft({
  isNew: routeIsNew,
  defaultTagId,
});

const tagModalOpen = tagsDraft.tagModalOpen;
const allTagsLoading = tagsDraft.allTagsLoading;
const allTagsError = tagsDraft.allTagsError;
const allTags = tagsDraft.allTags;
const tagBindingsLoading = tagsDraft.tagBindingsLoading;
const tagBindingsError = tagsDraft.tagBindingsError;
const tagsDirty = tagsDraft.tagsDirty;
const tagBindingsPayload = tagsDraft.tagBindingsPayload;
const attachedTagIds = tagsDraft.attachedTagIds;
const attachedTags = tagsDraft.attachedTags;
const openTagModal = tagsDraft.openTagModal;
const toggleTag = tagsDraft.toggleTag;
const removeTag = tagsDraft.removeTag;

function fromApi(resource: JsonApiResource): Partial<KnowledgeBlockForm> {
  const attrs = (resource.attributes || {}) as Record<string, unknown>;

  return {
    name: String(attrs.name || ''),
    version: String(attrs.version || ''),
    content: String(attrs.content || ''),
    image: parseImageAsset(attrs.image),
    external_id: typeof attrs.external_id === 'string' ? attrs.external_id : null,
    token_count: typeof attrs.token_count === 'number' ? attrs.token_count : null,
    can_edit: attrs.can_edit !== false,
    shared_incoming: Boolean(attrs.shared_incoming),
    shared_outgoing: Boolean(attrs.shared_outgoing),
    created_at: typeof attrs.created_at === 'string' ? attrs.created_at : null,
    updated_at: typeof attrs.updated_at === 'string' ? attrs.updated_at : null,
  };
}

const linkSpec = computed<LinkSpec | null>(() => {
  const linkTo = String(route.query.linkTo || '').trim();
  const ownerId = toIntId(route.query.linkId as any);
  if (!ownerId) return null;

  if (linkTo === 'bot') {
    return {
      basePath: '/api/ash/bot-knowledge-blocks',
      joinType: 'bot-knowledge-blocks',
      ownerIdAttr: 'bot_id',
      ownerId,
    };
  }

  if (linkTo === 'llm_configuration' || linkTo === 'llm-configuration') {
    return {
      basePath: '/api/ash/llm-configuration-knowledge-blocks',
      joinType: 'llm-configuration-knowledge-blocks',
      ownerIdAttr: 'llm_configuration_id',
      ownerId,
    };
  }

  if (linkTo === 'chat') {
    return {
      basePath: '/api/ash/chat-knowledge-blocks',
      joinType: 'chat-knowledge-blocks',
      ownerIdAttr: 'chat_id',
      ownerId,
    };
  }

  return null;
});

const linking = ref(false);
const linkedAfterCreate = ref(false);

async function linkToOwner(spec: LinkSpec, blockId: number) {
  if (linking.value) return;
  linking.value = true;

  try {
    const qs = new URLSearchParams();
    qs.set(`filter[${spec.ownerIdAttr}]`, String(spec.ownerId));
    qs.set('sort', 'sequence');
    const payload = await jsonApiList(spec.basePath, qs);
    const sequences = (payload.data || [])
      .map((r) => Number(((r.attributes || {}) as any).sequence ?? 0))
      .filter((n) => Number.isFinite(n));
    const nextSequence = Math.max(-1, ...sequences) + 1;

    await jsonApiCreate(spec.basePath, spec.joinType, {
      [spec.ownerIdAttr]: spec.ownerId,
      knowledge_block_id: blockId,
      enabled: true,
      sequence: nextSequence,
    });

    linkedAfterCreate.value = true;
  } catch (e) {
    console.error(e);
    alert('Failed to link knowledge block.');
  } finally {
    linking.value = false;
  }
}

const editor = useCrudEditor<KnowledgeBlockForm>({
  type: 'knowledge-blocks',
  basePath: '/api/ash/knowledge-blocks',
  indexPath: '/catalogs/knowledge-blocks',
  editPath: (id) => `/catalogs/knowledge-blocks/${id}`,
  defaultForm: () => ({
    name: '',
    version: '',
    content: '',
    image: null,
    external_id: null,
    token_count: null,
    can_edit: true,
    shared_incoming: false,
    shared_outgoing: false,
    created_at: null,
    updated_at: null,
  }),
  fromApi,
  toAttributes: (form) => ({
    name: form.name,
    version: form.version,
    content: form.content,
    ...(tagBindingsPayload.value === undefined ? {} : { tag_bindings: tagBindingsPayload.value }),
  }),
  normalizeForDirty: (form) => ({
    name: form.name,
    version: form.version,
    content: form.content,
    can_edit: form.can_edit,
    shared_incoming: form.shared_incoming,
    shared_outgoing: form.shared_outgoing,
  }),
  duplicatePath: (id) => `/api/ash/knowledge-blocks/${id}/duplicate`,
  preserveQueryKeys: ['defaultTagId', 'linkTo', 'linkId'],
  documentQuery: () => {
    const params = new URLSearchParams();
    params.set('include', KNOWLEDGE_BLOCK_DOCUMENT_INCLUDE);
    return params;
  },
  onDocument: (payload) => {
    tagsDraft.applyDocument(payload);
  },
  saveRelated: (payload) => saveRelated(toIntId(payload.data.id)),
});

const form = editor.form;
const contentDraftValue = toRef(form, 'content');
const errors = editor.errors;
const formErrors = computed(() => errors.formErrors.value);
const nameError = computed(() => (errors.hasField('name') ? errors.messageFor('name') : null));
const versionError = computed(() => (errors.hasField('version') ? errors.messageFor('version') : null));
const contentError = computed(() => (errors.hasField('content') ? errors.messageFor('content') : null));
const isNew = editor.isNew;
const loaded = editor.loaded;
const loading = editor.loading;
const loadError = editor.loadError;
const numericId = editor.numericId;
const sharedReadonly = computed(() => !isNew.value && form.can_edit === false);
const sharing = useResourceGroupSharing({
  resourceKey: 'knowledge-block-shares',
  resourceId: numericId,
  endpoint: (blockId) => `/api/bff/knowledge-blocks/${blockId}/shares`,
  enabled: computed(
    () =>
      !isNew.value &&
      !sharedReadonly.value &&
      !editor.deleting.value &&
      numericId.value != null
  ),
  fallbackShared: computed(() => form.shared_outgoing),
});

const managedSecrets = useManagedSecretsState({
  parent: 'knowledge-blocks',
  parentId: numericId,
  enabled: computed(() => !editor.deleting.value),
});
const managedSecretAttachments = managedSecrets.secrets;
const managedSecretsLoading = managedSecrets.loading;
const managedSecretsError = managedSecrets.error;
const managedSecretsDirty = managedSecrets.dirty;
const replaceManagedSecrets = managedSecrets.replaceSecrets;

const fileBindings = useKnowledgeBlockFileBindingsDraft({
  enabled: computed(() => !editor.deleting.value),
});
const fileAttachments = fileBindings.draft;
const filesLoading = fileBindings.loading;
const filesError = fileBindings.error;
const filesDirty = fileBindings.dirty;
const suppressFilesAutoLoad = ref(false);
const remoteUpdateAvailable = computed(
  () => editor.remoteUpdateAvailable.value || fileBindings.remoteUpdateAvailable.value
);

const reloadRemoteDocument = async () => {
  const reloadEditor = editor.remoteUpdateAvailable.value;
  const reloadFiles = fileBindings.remoteUpdateAvailable.value;
  if (reloadEditor) await editor.reloadRemoteDocument();
  if (reloadFiles) await fileBindings.reloadRemoteFiles();
};

const keepEditingRemoteDocument = () => {
  if (editor.remoteUpdateAvailable.value) editor.keepEditingRemoteDocument();
  if (fileBindings.remoteUpdateAvailable.value) fileBindings.keepEditingRemoteFiles();
};

const totalCount = editor.totalCount;
const positionNumber = editor.positionNumber;
const navDisabled = editor.navDisabled;
const goPrev = editor.goPrev;
const goNext = editor.goNext;
const blockTab = useEditorTabState<KnowledgeBlockTab>('knowledge-block', 'code');
const initializedTabForId = ref<string | null>(null);
const codeEditorRef = ref<KnowledgeBlockCodeEditorExpose | null>(null);

const tagsTabCount = computed(() => attachedTagIds.value.length);
const filesTabCount = computed(() => fileAttachments.value.length);
const secretsTabCount = computed(() => managedSecretAttachments.value.length);
const saving = computed(
  () =>
    editor.saving.value ||
    linking.value ||
    fileBindings.syncing.value ||
    managedSecrets.syncing.value
);
const duplicating = editor.duplicating;
const deleting = editor.deleting;
const duplicated = editor.duplicated;
const busy = computed(() => saving.value || duplicating.value || deleting.value);
const filesActionDisabled = computed(
  () =>
    busy.value ||
    sharedReadonly.value ||
    filesLoading.value ||
    (!isNew.value && !fileBindings.loaded.value)
);

watch(
  () => editor.idParam.value,
  () => {
    initializedTabForId.value = null;
    tagModalOpen.value = false;
    linkedAfterCreate.value = false;
    codeEditorRef.value?.resetScroll();
  }
);

watch(
  () => [editor.idParam.value, loaded.value, loading.value] as const,
  ([id, isLoaded, isLoading]) => {
    if (!isLoaded || isLoading) return;
    const currentId = id || 'new';
    if (initializedTabForId.value === currentId) return;
    blockTab.value = 'code';
    initializedTabForId.value = currentId;
  },
  { immediate: true }
);

const knowledgeBlockContentDraftStorageKey = computed(() => {
  if (isNew.value) {
    const linkTo = String(route.query.linkTo || '').trim();
    const linkId = String(route.query.linkId || '').trim();
    const tagId = defaultTagId.value ? String(defaultTagId.value) : '';
    return `ic.draft.knowledge_block.content.new.${linkTo}.${linkId}.${tagId}`;
  }

  const blockId = editor.numericId.value;
  return blockId ? `ic.draft.knowledge_block.content.${blockId}` : null;
});
const knowledgeBlockContentDraftRevision = computed(() => {
  if (isNew.value) {
    const linkTo = String(route.query.linkTo || '').trim();
    const linkId = String(route.query.linkId || '').trim();
    const tagId = defaultTagId.value ? String(defaultTagId.value) : '';
    return `new:${linkTo}:${linkId}:${tagId}`;
  }

  const blockId = editor.numericId.value;
  if (!blockId) return null;
  return form.updated_at || form.created_at || String(blockId);
});
const knowledgeBlockContentDraft = useLocalTextDraft({
  storageKey: knowledgeBlockContentDraftStorageKey,
  revision: knowledgeBlockContentDraftRevision,
  value: contentDraftValue,
  enabled: computed(() => loaded.value && !loading.value && !saving.value && !sharedReadonly.value),
  isDraft: computed(() => form.content !== editor.base.value.content && !sharedReadonly.value),
});
const dirty = computed(
  () => editor.dirty.value || tagsDirty.value || filesDirty.value || managedSecretsDirty.value
);
editor.registerDirtySource(
  () => tagsDirty.value || filesDirty.value || managedSecretsDirty.value
);
const guardDirty = computed(() => dirty.value && !busy.value);
const headerDirty = computed(() => dirty.value && !loading.value && !loadError.value);
useUnsavedChangesGuard(guardDirty);

function clearField(field: 'name' | 'version') {
  errors.clearField(field);
}

const save = async () => {
  if (busy.value) return;
  const contentDraftKeyBeforeSave = knowledgeBlockContentDraftStorageKey.value;

  suppressFilesAutoLoad.value = true;
  try {
    if (await editor.save()) knowledgeBlockContentDraft.clear(contentDraftKeyBeforeSave);
  } finally {
    suppressFilesAutoLoad.value = false;
  }
};

async function saveRelated(blockId: number | null): Promise<boolean> {
  if (!blockId) return false;
  const spec = linkSpec.value;
  const shouldLinkOwner = routeIsNew.value && Boolean(spec) && !linkedAfterCreate.value;
  const shouldSyncFiles = fileBindings.loaded.value && fileBindings.dirty.value && !sharedReadonly.value;
  const shouldSyncSecrets =
    managedSecrets.loaded.value && managedSecretsDirty.value && !sharedReadonly.value;

  if (shouldLinkOwner && spec) {
    await linkToOwner(spec, blockId);
  }

  let saved = true;
  try {
    if (shouldSyncFiles) {
      await fileBindings.sync(blockId);
    }
  } catch (error) {
    console.error(error);
    saved = false;
    blockTab.value = 'files';
    alert(getApiErrorMessage(error, 'Failed to save file changes.'));
  }

  try {
    if (shouldSyncSecrets) {
      await managedSecrets.sync(blockId);
    }
  } catch (error) {
    console.error(error);
    saved = false;
    blockTab.value = 'secrets';
    alert(getApiErrorMessage(error, translate('Failed to save secret changes.')));
  }
  return saved;
}

const cancelChanges = () => {
  if (busy.value) return;
  codeEditorRef.value?.resetScroll();
  editor.reset();
  tagsDraft.reset();
  fileBindings.reset();
  managedSecrets.reset();
};
const remove = editor.remove;
const duplicate = editor.duplicate;
const createNew = editor.createNew;
const goList = editor.goList;

watch(
  () => [editor.numericId.value, loaded.value, isNew.value] as const,
  ([blockId, isLoaded, newRecord]) => {
    if (!isLoaded) return;
    if (suppressFilesAutoLoad.value) return;

    if (newRecord || !blockId) {
      fileBindings.hydrate([]);
      return;
    }

    void fileBindings.load(blockId);
  },
  { immediate: true }
);

const handleFilesSelected = (files: File[]) => {
  if (!files.length || sharedReadonly.value || filesActionDisabled.value) return;

  fileBindings.addFiles(files);
};

const removeAttachment = (attachment: KnowledgeBlockFileDraftItem) => {
  if (sharedReadonly.value) return;
  fileBindings.remove(attachment.id);
};

function toggleAttachmentEnabled(attachment: KnowledgeBlockFileDraftItem, enabled: boolean) {
  if (sharedReadonly.value) return;

  fileBindings.setEnabled(attachment.id, enabled);
}
</script>
