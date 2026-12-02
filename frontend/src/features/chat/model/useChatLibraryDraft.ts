import { computed, ref, type ComputedRef, type Ref } from 'vue';

import { isHttpError } from '@/api/client';
import { jsonApiGet, toIntId, type JsonApiResource, type JsonApiSingleResponse } from '@/api/jsonApi';
import { createRecordset } from '@/features/catalogs/model/recordsets';
import { useChatBindingOverrides } from '@/features/chat/model/useChatBindingOverrides';
import type { ChatBindingOption, ChatBindingOverride } from '@/features/chat/types';
import { updateChatRecord } from '@/features/chat/chatAshApi';
import { useKnowledgeBlockNewDraft } from '@/features/catalogs/model/useKnowledgeBlockNewDraft';
import { parseImageAsset } from '@/features/media/image';
import { serverStateKeys, serverStateQueryClient } from '@/features/serverState/queryClient';
import {
  moveToolBindingInList,
  markShadowedToolBindings,
  normalizeToolBindingSequences,
  removeToolBindingFromList,
  setToolBindingEnabledInList,
  validateNewToolBinding,
} from '@/features/tools/model/toolBindings';
import { useToolInstanceLibrary } from '@/features/tools/model/toolInstances';
import type {
  ChatKnowledgeBlock,
  ChatToolBinding,
  KnowledgeBlock,
  ToolInstanceOption,
} from '@/types/api';
import {
  ChatBlockLink,
  ChatToolBindingLink,
  jsonStable,
  normalizeChatBlocksForCompare,
  normalizeChatToolsForCompare,
} from '@/features/chat/model/chatViewModel.shared';

type Params = {
  chatId: ComputedRef<number>;
  readOnly: ComputedRef<boolean>;
  knowledgeBlocks: Ref<KnowledgeBlock[]>;
  toolLibrary: Ref<ToolInstanceOption[]>;
  stackOpen: (payload: { path: string; query?: Record<string, string> }) => void;
  reloadChat: () => Promise<void>;
};

type HydratePayload = {
  chatBlocks: ChatKnowledgeBlock[];
  chatToolBindings: ChatToolBinding[];
  bindingOptions?: ChatBindingOption[];
};

const toChatBlockLinks = (bindings: ChatKnowledgeBlock[]) =>
  (bindings || []).map((b) => ({
    id: b.id,
    block: b.knowledge_block_id,
    enabled: Boolean(b.enabled),
    sequence: Number(b.sequence) || 0,
  }));

const toChatToolBindingLinks = (bindings: ChatToolBinding[]) =>
  (bindings || []).map((binding) => ({
    id: binding.id,
    alias: String(binding.alias || '').trim(),
    tool_instance_id: Number(binding.tool_instance_id) || 0,
    enabled: Boolean(binding.enabled),
    sequence: Number(binding.sequence) || 0,
  }));

const normalizeSequences = (items: ChatBlockLink[]) => [...items].map((item, idx) => ({ ...item, sequence: idx }));
const cloneChatBlocks = (items: ChatBlockLink[]) => (items || []).map((item) => ({ ...item }));
const cloneChatToolBindings = (items: ChatToolBindingLink[]) => (items || []).map((item) => ({ ...item }));

const toOptionalInt = (value: unknown) => {
  if (typeof value === 'number' && Number.isFinite(value)) return Math.trunc(value);
  if (typeof value === 'string' && value.trim() !== '') {
    const parsed = Number(value);
    if (Number.isFinite(parsed)) return Math.trunc(parsed);
  }
  return null;
};

const parseKnowledgeBlockCatalogResource = (resource: JsonApiResource | null | undefined): KnowledgeBlock | null => {
  if (!resource) return null;
  const id = toIntId(resource.id);
  if (!id) return null;
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  return {
    id,
    name: String(attrs.name || ''),
    image: parseImageAsset(attrs.image),
    version: typeof attrs.version === 'string' ? attrs.version : null,
    token_count: toOptionalInt(attrs.token_count),
  } satisfies KnowledgeBlock;
};

export function useChatLibraryDraft(params: Params) {
  const chatBlocksOriginal = ref<ChatBlockLink[]>([]);
  const chatBlocksDraft = ref<ChatBlockLink[]>([]);
  let tempChatBlockId = -1;

  const chatToolBindingsOriginal = ref<ChatToolBindingLink[]>([]);
  const chatToolBindingsDraft = ref<ChatToolBindingLink[]>([]);
  let tempChatToolBindingId = -1;

  const savingChatChanges = ref(false);
  const newChatToolInstanceIds = ref<number[]>([]);

  const chatBlocksPickerOpen = ref(false);
  const chatBlocksPickerSelection = ref<number[]>([]);

  const chatBlocks = computed(() => chatBlocksDraft.value);
  const chatToolBindings = computed(() =>
    markShadowedToolBindings(chatToolBindingsDraft.value, 'Another enabled chat tool with this alias has priority.')
  );
  const linkedChatBlockIds = computed(() => chatBlocksDraft.value.map((b) => b.block));

  const toolInstanceLibrary = useToolInstanceLibrary(params.toolLibrary);

  const overrides = useChatBindingOverrides();
  const blocksDirty = computed(() => jsonStable(normalizeChatBlocksForCompare(chatBlocksOriginal.value)) !==
    jsonStable(normalizeChatBlocksForCompare(chatBlocksDraft.value)));
  const toolsDirty = computed(() => jsonStable(normalizeChatToolsForCompare(chatToolBindingsOriginal.value)) !==
    jsonStable(normalizeChatToolsForCompare(chatToolBindingsDraft.value)));
  const chatTabDirty = computed(() => blocksDirty.value || toolsDirty.value || overrides.changes.value.length > 0);

  const hydrate = (
    { chatBlocks, chatToolBindings, bindingOptions = [] }: HydratePayload,
    { preserveDraft = false }: { preserveDraft?: boolean } = {}
  ) => {
    const keepBlocks = preserveDraft && blocksDirty.value;
    const keepTools = preserveDraft && toolsDirty.value;
    chatBlocksOriginal.value = normalizeSequences(toChatBlockLinks(chatBlocks || []));
    chatToolBindingsOriginal.value = normalizeToolBindingSequences(toChatToolBindingLinks(chatToolBindings || []));
    if (!keepBlocks) chatBlocksDraft.value = cloneChatBlocks(chatBlocksOriginal.value);
    if (!keepTools) {
      chatToolBindingsDraft.value = cloneChatToolBindings(chatToolBindingsOriginal.value);
      newChatToolInstanceIds.value = [];
    }
    overrides.hydrate(bindingOptions, preserveDraft);
  };

  const setBindingOverride = (write: ChatBindingOverride) => {
    if (!params.readOnly.value) overrides.set(write);
  };

  const cancelChatChanges = () => {
    if (params.readOnly.value) return;
    chatBlocksDraft.value = cloneChatBlocks(chatBlocksOriginal.value);
    chatToolBindingsDraft.value = cloneChatToolBindings(chatToolBindingsOriginal.value);
    newChatToolInstanceIds.value = [];
    overrides.cancel();
  };

  const saveChatChanges = async () => {
    const chatId = params.chatId.value;
    if (params.readOnly.value || !chatId || savingChatChanges.value || !chatTabDirty.value) return;
    const savedBlocks = blocksDirty.value ? cloneChatBlocks(chatBlocksDraft.value) : null;
    const savedTools = toolsDirty.value ? cloneChatToolBindings(chatToolBindingsDraft.value) : null;
    const savedOverrides = overrides.changes.value;
    savingChatChanges.value = true;

    try {
      await updateChatRecord(chatId, {
        ...(savedBlocks && {
          knowledge_block_bindings: savedBlocks.map((binding) => ({
            ...(binding.id > 0 ? { id: binding.id } : {}),
            knowledge_block_id: binding.block,
            enabled: binding.enabled,
          })),
        }),
        ...(savedTools && {
          tool_bindings: savedTools.map((binding) => ({
            ...(binding.id > 0 ? { id: binding.id } : {}),
            tool_instance_id: binding.tool_instance_id,
            enabled: binding.enabled,
          })),
        }),
        ...(savedOverrides.length > 0 && { binding_overrides: savedOverrides }),
      });

      // Only the submitted snapshot is saved; later edits remain a local draft.
      if (params.chatId.value !== chatId) return;
      if (savedBlocks) chatBlocksOriginal.value = savedBlocks;
      if (savedTools) chatToolBindingsOriginal.value = savedTools;
      overrides.accept(savedOverrides);
      await params.reloadChat();
    } catch (error) {
      if (chatId !== params.chatId.value) return;
      console.error(error);
      window.alert(error instanceof Error ? error.message : 'Failed to save chat changes.');
      if (savedOverrides.length && isHttpError(error) &&
          [400, 403, 404, 409, 422].includes(error.status)) {
        // A target may have been unlinked or unshared while the panel was open.
        await params.reloadChat().catch((cause) => console.warn('Failed to refresh chat settings.', cause));
      }
    } finally {
      savingChatChanges.value = false;
    }
  };

  const openChatBlocksPicker = () => {
    if (params.readOnly.value) return;
    chatBlocksPickerSelection.value = [];
    chatBlocksPickerOpen.value = true;
  };

  const openChatBlockEditor = (blockId: number, ids = chatBlocks.value.map((row) => row.block)) => {
    const recordsetKey = createRecordset([...new Set(ids.filter((id) => id > 0))]);
    params.stackOpen({ path: `/catalogs/knowledge-blocks/${blockId}`, query: { recordsetKey } });
  };

  const openChatToolEditor = (toolInstanceId: number, ids = chatToolBindings.value.map((row) => row.tool_instance_id)) => {
    const recordsetKey = createRecordset([...new Set(ids.filter((id) => id > 0))]);
    params.stackOpen({ path: `/catalogs/tools/${toolInstanceId}`, query: { recordsetKey } });
  };

  const moveChatBlock = (binding: ChatBlockLink, delta: number) => {
    if (params.readOnly.value) return;
    const idx = chatBlocksDraft.value.findIndex((item) => item.id === binding.id);
    if (idx === -1) return;
    const nextIndex = idx + delta;
    if (nextIndex < 0 || nextIndex >= chatBlocksDraft.value.length) return;
    const next = [...chatBlocksDraft.value];
    const current = next[idx];
    next[idx] = next[nextIndex];
    next[nextIndex] = current;
    chatBlocksDraft.value = normalizeSequences(next);
  };

  const removeChatBlock = (bindingId: number) => {
    if (params.readOnly.value) return;
    chatBlocksDraft.value = chatBlocksDraft.value.filter((binding) => binding.id !== bindingId);
  };

  const setChatBlockEnabled = (bindingId: number, enabled: boolean) => {
    if (params.readOnly.value) return;
    chatBlocksDraft.value = chatBlocksDraft.value.map((binding) =>
      binding.id === bindingId ? { ...binding, enabled } : binding
    );
  };

  const chatBlockName = (blockId: number) => {
    const block = (params.knowledgeBlocks.value || []).find((item) => item.id === blockId);
    return block?.name || `Block #${blockId}`;
  };

  const chatBlockImage = (blockId: number) => {
    const block = (params.knowledgeBlocks.value || []).find((item) => item.id === blockId);
    return block?.image || null;
  };

  const chatBlockVersion = (blockId: number) => {
    const block = (params.knowledgeBlocks.value || []).find((item) => item.id === blockId);
    return block?.version || '';
  };

  const chatBlockTokenCount = (blockId: number) => {
    const block = (params.knowledgeBlocks.value || []).find((item) => item.id === blockId);
    return block?.token_count ?? null;
  };

  const chatBlockMeta = (_binding: ChatBlockLink) => {
    return '';
  };

  const addChatToolBinding = (toolInstanceIds?: number[]) => {
    if (params.readOnly.value) return false;
    const ids = Array.from(
      new Set((toolInstanceIds ?? newChatToolInstanceIds.value).map((id) => Number(id || 0)).filter(Boolean))
    );
    if (!ids.length) {
      window.alert('Choose a tool.');
      return false;
    }

    const next = normalizeToolBindingSequences(chatToolBindingsDraft.value);
    const added = [...next];

    for (const toolInstanceId of ids) {
      const alias = toolInstanceLibrary.toolLibraryById.value.get(toolInstanceId)?.alias || '';
      const validationError = validateNewToolBinding({
        toolInstanceId,
        alias,
        bindings: added,
        messages: {
          missingTool: 'Choose a tool.',
          duplicateTool: 'Tool is already linked to this chat.',
          duplicateAlias: 'Alias is already used in this chat.',
        },
      });

      if (validationError) {
        window.alert(validationError);
        return false;
      }

      added.push({
        id: tempChatToolBindingId--,
        alias,
        tool_instance_id: toolInstanceId,
        enabled: true,
        sequence: added.length,
      });
    }

    chatToolBindingsDraft.value = normalizeToolBindingSequences(added);
    newChatToolInstanceIds.value = [];
    return true;
  };

  const moveChatToolBinding = (binding: ChatToolBindingLink, delta: number) => {
    if (params.readOnly.value) return;
    chatToolBindingsDraft.value = moveToolBindingInList(chatToolBindingsDraft.value, binding.id, delta);
  };

  const removeChatToolBinding = (bindingId: number) => {
    if (params.readOnly.value) return;
    chatToolBindingsDraft.value = removeToolBindingFromList(chatToolBindingsDraft.value, bindingId);
  };

  const setChatToolBindingEnabled = (bindingId: number, enabled: boolean) => {
    if (params.readOnly.value) return;
    chatToolBindingsDraft.value = setToolBindingEnabledInList(chatToolBindingsDraft.value, bindingId, enabled);
  };

  const addChatBlocks = (blockIds: number[]) => {
    if (params.readOnly.value) return;
    const existing = new Set(linkedChatBlockIds.value);
    const additions = (blockIds || []).filter((id) => !existing.has(id));
    if (!additions.length) return;

    const base = normalizeSequences(chatBlocksDraft.value);
    const next = [...base];
    let seq = next.length;
    for (const id of additions) {
      seq += 1;
      next.push({ id: tempChatBlockId--, block: id, enabled: true, sequence: seq });
    }
    chatBlocksDraft.value = normalizeSequences(next);
  };

  const removeChatBlocksByBlockIds = (blockIds: number[]) => {
    if (params.readOnly.value) return;
    const ids = new Set((blockIds || []).filter((id) => id > 0));
    if (!ids.size) return;
    chatBlocksDraft.value = normalizeSequences(chatBlocksDraft.value.filter((binding) => !ids.has(binding.block)));
  };

  const mergeKnowledgeBlockCatalogRows = (blocks: KnowledgeBlock[]) => {
    const byId = new Map<number, KnowledgeBlock>();
    for (const block of params.knowledgeBlocks.value || []) byId.set(block.id, block);
    for (const block of blocks || []) byId.set(block.id, block);
    params.knowledgeBlocks.value = Array.from(byId.values()).sort((a, b) => a.name.localeCompare(b.name) || a.id - b.id);
  };

  const newBlockDraft = useKnowledgeBlockNewDraft({
    linkedBlockIds: () => linkedChatBlockIds.value,
    onBlocksCreated: async (createdIds) => {
      // Saving the editor already cached the canonical document; show it without another request.
      const cachedBlocks = createdIds.map((id) => {
        const document = serverStateQueryClient.getQueryData<JsonApiSingleResponse>(
          serverStateKeys.detail('knowledge-blocks', id, 'editor-document')
        );
        return parseKnowledgeBlockCatalogResource(document?.data);
      });
      mergeKnowledgeBlockCatalogRows(cachedBlocks.filter((block): block is KnowledgeBlock => Boolean(block)));
      addChatBlocks(createdIds);

      const missingIds = createdIds.filter((_id, index) => !cachedBlocks[index]);
      if (!missingIds.length) return;
      const fetchedBlocks = await Promise.all(missingIds.map((id) => fetchKnowledgeBlockCatalogRow(id)));
      mergeKnowledgeBlockCatalogRows(fetchedBlocks.filter((block): block is KnowledgeBlock => Boolean(block)));
    },
    onBlocksRemoved: (removedIds) => {
      removeChatBlocksByBlockIds(removedIds);
    },
  });

  const fetchKnowledgeBlockCatalogRow = async (blockId: number) => {
    try {
      const qs = new URLSearchParams();
      qs.set('fields[knowledge-blocks]', 'name,version,token_count,image');
      const payload = await jsonApiGet(`/api/ash/knowledge-blocks/${blockId}`, qs);
      return parseKnowledgeBlockCatalogResource(payload.data);
    } catch (error) {
      console.warn('Failed to refresh chat knowledge block option.', error);
      return null;
    }
  };

  return {
    bindingOptions: overrides.options,
    clearBindingOptions: () => overrides.hydrate([]),
    setBindingOverride,
    chatBlocks,
    chatToolBindings,
    chatTabDirty,
    savingChatChanges,
    newChatToolInstanceIds,
    chatBlocksPickerOpen,
    chatBlocksPickerSelection,
    linkedChatBlockIds,
    hydrate,
    cancelChatChanges,
    saveChatChanges,
    openChatBlocksPicker,
    openNewBlock: newBlockDraft.openNewBlock,
    openChatBlockEditor,
    openChatToolEditor,
    moveChatBlock,
    removeChatBlock,
    setChatBlockEnabled,
    chatBlockName,
    chatBlockImage,
    chatBlockVersion,
    chatBlockTokenCount,
    chatBlockMeta,
    toolLabel: toolInstanceLibrary.toolLabel,
    toolTypeLabel: toolInstanceLibrary.toolTypeLabel,
    toolIsOutlet: toolInstanceLibrary.toolIsOutlet,
    toolIsOnline: toolInstanceLibrary.toolIsOnline,
    addChatToolBinding,
    moveChatToolBinding,
    removeChatToolBinding,
    setChatToolBindingEnabled,
    addChatBlocks,
  };
}
