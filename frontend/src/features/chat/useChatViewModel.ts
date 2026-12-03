import { computed, onBeforeUnmount, onMounted, ref, watch, type ComponentPublicInstance } from 'vue';
import { useRoute, useRouter } from 'vue-router';

import { useSessionAuth } from '@/features/auth/session';
import { api, getApiErrorMessage, isHttpError } from '@/api/client';
import { isChatReadStateConflict } from '@/features/chat/chatReadState';
import { continueChatRecord } from '@/features/chat/chatAshApi';
import { buildChatHtmlExport } from '@/features/chat/chatHtmlExport';
import { useChatContextPanel } from '@/features/chat/model/useChatContextPanel';
import { useChatComposerRuntime } from '@/features/chat/model/useChatComposerRuntime';
import { useChatHeaderControls } from '@/features/chat/model/useChatHeaderControls';
import { useChatInspectors } from '@/features/chat/model/useChatInspectors';
import { useChatLibraryDraft } from '@/features/chat/model/useChatLibraryDraft';
import { useChatMessageActions } from '@/features/chat/model/useChatMessageActions';
import { useChatReadStateRuntime } from '@/features/chat/model/useChatReadStateRuntime';
import { useChatQueueRuntime } from '@/features/chat/model/useChatQueueRuntime';
import { useOutletStatusPolling } from '@/features/tools/model/useOutletStatusPolling';
import {
  useChatUiChrome,
} from '@/features/chat/model/useChatUiChrome';
import {
  clearActiveWebPushChat,
  closeWebPushNotificationsForChat,
  markWebPushGenerationSeen,
  setActiveWebPushChat,
} from '@/features/push/webPush';
import {
  type ChatIdleStatePayload,
  type ChatQueuedMessage,
  type ChatPromptContextPayload,
  type ChatSettingsStatePayload,
  type ChatStatePayload,
  type Counters,
} from '@/features/chat/model/chatViewModel.shared';
import { SOURCE_LABELS } from '@/features/chat/types';
import { useNavigationStack } from '@/features/stack/navigationStack';
import { useStackLayer } from '@/features/stack/useStackLayer';
import { useStackNavigation } from '@/features/stack/useStackNavigation';
import { usePageTitleOverride } from '@/features/app/documentTitle';
import { useRecoverableRead } from '@/features/app/useRecoverableRead';
import { useChatServerEvents } from '@/features/chat/chatServerEvents';
import type {
  Bot,
  Chat,
  ChatBranchMessage,
  ForkContext,
  ChatExportPayload,
  ChatRelationSummary,
  ChatRelations,
  Group,
  KnowledgeBlock,
  LlmConfiguration,
  ToolInstanceOption,
} from '@/types/api';
import { isFileSaveAbort, saveBlobAsFile } from '@/utils/download';
import { translate } from '@/i18n';
import {
  fallbackChildRelationsForBranch,
  hasPositionedForkAnchor,
  parentForkRelationForMessage,
  parentRelationBannerForBranch,
} from '@/features/chat/model/chatRelations';

type ChatShareEligibility = {
  id: number;
  eligible: boolean;
  disabled_reason?: string | null;
};

type ChatShareState = {
  group_ids?: number[];
  eligible_group_ids?: number[];
  group_eligibility?: ChatShareEligibility[];
};

const CHAT_IDLE_POLL_DELAY_MS = 5_000;
const CHAT_IDLE_ACTIVE_POLL_DELAY_MS = 1_500;
const CHAT_IDLE_POLL_RETRY_DELAY_MS = 15_000;
const CHAT_IDLE_ACTIVE_POLL_RETRY_DELAY_MS = 3_000;
const CHAT_IDLE_IMMEDIATE_THROTTLE_MS = 1_500;

function getQueryString(value: unknown) {
  if (Array.isArray(value)) {
    const firstString = value.find((item) => typeof item === 'string');
    return firstString || '';
  }
  return typeof value === 'string' ? value : '';
}

function readChatListReturnTarget(value: unknown) {
  const raw = getQueryString(value).trim();
  if (
    raw === '/' ||
    raw === '/chats' ||
    raw.startsWith('/?') ||
    raw.startsWith('/#') ||
    raw.startsWith('/chats?') ||
    raw.startsWith('/chats#')
  ) {
    return raw;
  }
  return '/chats';
}

const emptyChatRelations = (): ChatRelations => ({
  parent: null,
  children_by_message_id: {},
  children_without_message: [],
});

export function useChatViewModel() {
  const route = useRoute();
  const router = useRouter();
  const stackNav = useStackNavigation();
  const stack = useNavigationStack();
  const layer = useStackLayer();
  const chatId = computed(() => Number(route.params.id));
  const chatsReturnTarget = computed(() => readChatListReturnTarget(route.query.returnTo));
  const chatRouteTarget = (id: number, query: Record<string, string> = {}) => ({
    path: `/chats/${id}`,
    query,
  });

  const navigateToChat = (id: number, query: Record<string, string> = {}) => {
    const target = chatRouteTarget(id, query);
    if (stack.active.value) return stackNav.push(target);
    return router.push(target);
  };

  const navigateToChatPath = (path: string, query: Record<string, string> = {}) => {
    const target = Object.keys(query).length ? { path, query } : { path };
    if (stack.active.value) return stackNav.replace(target);
    return router.push(target);
  };

  const goToChats = () => {
    if (stack.active.value) return stackNav.close();
    return router.push(chatsReturnTarget.value);
  };

  const ui = useChatUiChrome();

  const loaded = ref(false);
  const loadError = ref('');
  const chatUnavailable = ref(false);
  const initialChatRead = useRecoverableRead<ChatStatePayload>({
    key: () => `chat:${chatId.value}`,
    label: 'Chat',
  });
  const chatSettingsRead = useRecoverableRead<ChatSettingsStatePayload>({
    key: () => `chat-settings:${chatId.value}`,
    label: 'Chat settings',
  });
  const chatSettingsStatus = ref<'idle' | 'loading' | 'ready' | 'error'>('idle');
  const chatSettingsError = ref('');
  const chatSettingsReady = computed(() => chatSettingsStatus.value === 'ready');

  const chat = ref<Chat | null>(null);
  const chatNote = ref('');
  const snoozeOpen = ref(false);
  const readRuntime = useChatReadStateRuntime({
    chatId,
    active: layer.active,
    refresh: async () => {
      if (loaded.value && chat.value) await loadChatSafe({ mode: 'soft', includeSettings: false });
    },
  });
  const changeReadState = async (action: () => Promise<void>) => {
    ui.closeMenu();
    try {
      await action();
      return true;
    } catch (error) {
      window.alert(isChatReadStateConflict(error)
        ? translate('Chat state changed. Please try again.')
        : getApiErrorMessage(error, translate('Failed to update chat state.')));
      return false;
    }
  };
  const archiveChat = async () => {
    const id = chatId.value;
    if (await changeReadState(readRuntime.archive) &&
        !disposed && layer.active.value && chatId.value === id && readRuntime.state.value?.is_archived) {
      await goToChats();
    }
  };
  const snoozeChat = async (until: string) => {
    if (await changeReadState(() => readRuntime.snooze(until))) snoozeOpen.value = false;
  };

  const canEdit = computed(() => chat.value?.can_edit !== false);
  const sharedReadonly = computed(() => chat.value?.can_edit === false && chat.value?.shared_incoming === true);
  const historyReadonly = computed(() => !canEdit.value || chat.value?.history_read_only === true);
  const forkContext = ref<ForkContext | null>(null);
  const branch = ref<ChatBranchMessage[]>([]);
  const queuedMessages = ref<ChatQueuedMessage[]>([]);
  const relations = ref<ChatRelations>(emptyChatRelations());
  const counters = ref<Counters>({
    prompt_token_count: 0,
    history_token_count: 0,
    history_message_count: 0,
  });

  const promptSources = ref<ChatSettingsStatePayload['prompt_sources']>({
    bot: [],
    chat: [],
    configuration: [],
    user: [],
  });
  const promptBlocks = ref<ChatSettingsStatePayload['prompt_blocks']>([]);
  const compiledPromptText = ref('');

  const bots = ref<Bot[]>([]);
  const noBotSortActivityAt = ref<string | null>(null);
  const chatBlockCount = ref(0);
  const chatToolCount = ref(0);
  const llmConfigurations = ref<LlmConfiguration[]>([]);
  const knowledgeBlocks = ref<KnowledgeBlock[]>([]);
  const toolLibrary = ref<ToolInstanceOption[]>([]);
  const artifactToolsAvailable = ref(false);

  const activeGenerationId = ref<number | null>(null);
  const cancelingGenerationId = ref<number | null>(null);
  const chatIdleRevision = ref<string | null>(null);
  const continuingConversation = ref(false);
  const handoffPending = ref(false);
  const parentRelation = computed(() => relations.value.parent || null);
  const fallbackChildRelations = computed(() =>
    fallbackChildRelationsForBranch(
      relations.value.children_without_message || [],
      branch.value.map((message) => message.id)
    )
  );
  const childRelationsForMessage = (messageId?: number | null): ChatRelationSummary[] => {
    if (!messageId) return [];
    return relations.value.children_by_message_id?.[String(messageId)] || [];
  };
  const positionedForkRelationsForMessage = (messageId?: number | null): ChatRelationSummary[] =>
    childRelationsForMessage(messageId).filter(
      (relation) =>
        hasPositionedForkAnchor(relation) && relation.anchor_message_id === messageId
    );
  const positionedParentForkRelationForMessage = (
    messageId?: number | null
  ): ChatRelationSummary | null =>
    parentForkRelationForMessage(parentRelation.value, messageId);
  const parentRelationBanner = computed(() =>
    parentRelationBannerForBranch(
      parentRelation.value,
      branch.value.map((message) => message.id)
    )
  );
  const trailingChildRelationsForMessage = (messageId?: number | null): ChatRelationSummary[] => {
    const positionedChatIds = new Set(
      positionedForkRelationsForMessage(messageId).map((relation) => relation.chat_id)
    );

    return childRelationsForMessage(messageId).filter(
      (relation) => !positionedChatIds.has(relation.chat_id)
    );
  };
  const hasActiveChildGeneration = computed(() => {
    const groupedChildren = Object.values(relations.value.children_by_message_id || {}).flat();
    const fallbackChildren = relations.value.children_without_message || [];

    return [...groupedChildren, ...fallbackChildren].some(
      (relation) => typeof relation.active_generation_message_id === 'number'
    );
  });
  const shareModalOpen = ref(false);
  const shareGroups = ref<Group[]>([]);
  const sharedGroupIds = ref<number[]>([]);
  const shareDisabledGroupIds = ref<number[]>([]);
  const shareDisabledGroupReasons = ref<Record<number, string>>({});
  const shareLoading = ref(false);
  const shareSaving = ref(false);
  const exportHtmlSaving = ref(false);
  const exportHtmlError = ref('');

  type TemplateRefValue = Element | ComponentPublicInstance | null;

  const toHTMLElement = (el: TemplateRefValue) => (el instanceof HTMLElement ? el : null);

  const setMenuRef = (el: TemplateRefValue) => {
    ui.menuRef.value = toHTMLElement(el);
  };

  const setMenuAnchorRef = (el: TemplateRefValue) => {
    ui.menuAnchorRef.value = toHTMLElement(el);
  };

  const setMenuButtonRef = (el: TemplateRefValue) => {
    ui.menuButtonRef.value = toHTMLElement(el);
  };

  const refreshPromptContextFromServer = async () => {
    if (!chatId.value) return;
    const payload = await api.get<ChatPromptContextPayload>(`/api/bff/chat-state/${chatId.value}/prompt-context`);
    promptSources.value = payload.prompt_sources || promptSources.value;
    promptBlocks.value = payload.prompt_blocks || [];
    compiledPromptText.value = payload.compiled_prompt_text || '';
    counters.value = payload.counters || counters.value;
  };

  const headerControls = useChatHeaderControls({
    chatId,
    routeFullPath: () => route.fullPath,
    chat,
    chatNote,
    canEdit,
    bots,
    noBotSortActivityAt,
    chatBlockCount,
    chatToolCount,
    llmConfigurations,
    artifactToolsAvailable,
    activeGenerationId,
    branch,
    menuOpen: ui.menuOpen,
    deleting: ui.deleting,
    toggleMenu: ui.toggleMenu,
    closeMenu: ui.closeMenu,
    stackOpen: stackNav.open,
    pushRoute: async (path, query = {}) => {
      if (path === '/') {
        await goToChats();
        return;
      }
      if (path.startsWith('/chats/')) {
        await navigateToChatPath(path, query);
        return;
      }
      await (Object.keys(query).length ? router.push({ path, query }) : router.push(path));
    },
    reloadChat: () => loadChat({ mode: 'soft' }),
    refreshPromptContext: () => refreshPromptContextFromServer(),
  });
  const handoffDisabled = computed(
    () =>
      !canEdit.value ||
      Boolean(activeGenerationId.value) ||
      headerControls.isConfigSyncPending.value ||
      handoffPending.value
  );
  const chatDocumentTitle = computed(() => {
    if (!chat.value || chatUnavailable.value) return 'Chat';
    return headerControls.chatFullTitle.value || 'Chat';
  });

  usePageTitleOverride(chatDocumentTitle);

  const contextPanel = useChatContextPanel({
    chatId,
    branch,
    readOnly: historyReadonly,
    promptSources,
    promptBlocks,
    promptTokenCount: computed(() => counters.value.prompt_token_count),
    currentConfig: headerControls.currentConfig,
    currentBotInfo: headerControls.currentBotInfo,
    isMobile: ui.isMobile,
    leftOpen: ui.leftOpen,
    messageConfigLabel: headerControls.messageConfigLabel,
    routeFullPath: () => route.fullPath,
    routeQuery: () => route.query as Record<string, unknown>,
    replaceRouteQuery: async (query) => {
      await router.replace({ path: route.path, query });
    },
    stackOpen: stackNav.open,
  });
  const scrollToLastMessageIfLayerActive: typeof contextPanel.scrollToLastMessage = async (opts) => {
    if (!layer.active.value) return;
    await contextPanel.scrollToLastMessage(opts);
  };

  let getOpenWorkingPollRequest: (messageId: number) => string | null = () => null;
  let getOpenWorkingPollSync: (messageId: number) => string | undefined = () => undefined;
  let getOpenWorkingPollRevision: (messageId: number) => string | undefined = () => undefined;
  let applyWorkingPoll: Parameters<typeof useChatComposerRuntime>[0]['applyWorkingPoll'] = () => {};
  const replaceQueuedMessages = (messages: ChatQueuedMessage[]) => {
    queuedMessages.value = Array.isArray(messages) ? messages : [];
  };

  const upsertQueuedMessage = (message: ChatQueuedMessage) => {
    if (message.status === 'delivered' || message.status === 'canceled') {
      queuedMessages.value = queuedMessages.value.filter((item) => item.id !== message.id);
      return;
    }

    const exists = queuedMessages.value.some((item) => item.id === message.id);
    queuedMessages.value = exists
      ? queuedMessages.value.map((item) => item.id === message.id ? message : item)
      : [...queuedMessages.value, message];
  };

  const { currentUser } = useSessionAuth();
  const composerRuntime = useChatComposerRuntime({
    draftUserId: computed(() => currentUser.value?.id ?? null),
    draftOwned: computed(() => chat.value?.id === chatId.value && chat.value?.can_edit === true && chat.value?.shared_incoming !== true),
    chatId,
    branch,
    readOnly: sharedReadonly,
    loadError,
    fileUploadPolicy: headerControls.fileUploadPolicy,
    waitForConfigSync: headerControls.waitForConfigSync,
    activeGenerationId,
    cancelingGenerationId,
    queuedMessages,
    draftReady: computed(() => loaded.value && chat.value?.id === chatId.value),
    autoScrollEnabled: computed(() => layer.active.value),
    scrollToLastMessage: scrollToLastMessageIfLayerActive,
    getOpenWorkingPollRequest: (messageId) => getOpenWorkingPollRequest(messageId),
    getOpenWorkingPollSync: (messageId) => getOpenWorkingPollSync(messageId),
    getOpenWorkingPollRevision: (messageId) => getOpenWorkingPollRevision(messageId),
    applyWorkingPoll: (messageId, payload) => applyWorkingPoll?.(messageId, payload),
    onQueuedMessagesUpdated: replaceQueuedMessages,
    onQueuedMessageCreated: upsertQueuedMessage,
    onGenerationSettled: async (messageId, status) => {
      if (layer.active.value && document.visibilityState === 'visible' && document.hasFocus()) {
        markWebPushGenerationSeen(chatId.value, messageId, status);
        closeWebPushNotificationsForChat(chatId.value);
      }
      await loadChatSafe({ mode: 'soft', includeSettings: false });
    },
  });

  const messageActions = useChatMessageActions({
    historyReadOnly: historyReadonly,
    chatId,
    chat,
    readOnly: sharedReadonly,
    branch,
    selectedConfig: headerControls.selectedConfig,
    fileUploadPolicy: headerControls.fileUploadPolicy,
    waitForConfigSync: headerControls.waitForConfigSync,
    messageConfigLabel: headerControls.messageConfigLabel,
    startPolling: composerRuntime.startPolling,
    scrollToLastMessage: scrollToLastMessageIfLayerActive,
    ensurePendingFilesUploaded: composerRuntime.ensurePendingFilesUploaded,
    addPendingFilesToCollection: composerRuntime.addPendingFilesToCollection,
    setPendingFileOriginalInCollection: composerRuntime.setPendingFileOriginalInCollection,
    removePendingFileFromCollection: composerRuntime.removePendingFileFromCollection,
    clearPendingFilesCollection: composerRuntime.clearPendingFilesCollection,
    pushChatRoute: async (id) => {
      await navigateToChat(id);
    },
    afterBranchSwitched: contextPanel.rerunBranchSearch,
    applyServerConfiguration: headerControls.applyServerConfiguration,
    uploadPolicyForConfig: headerControls.uploadPolicyForConfig,
  });

  getOpenWorkingPollRequest = messageActions.getOpenWorkingPollRequest;
  getOpenWorkingPollSync = messageActions.getOpenWorkingPollSync;
  getOpenWorkingPollRevision = messageActions.getOpenWorkingPollRevision;
  applyWorkingPoll = messageActions.applyWorkingPoll;

  const queueRuntime = useChatQueueRuntime({
    chatId,
    queuedMessages,
    composerDraft: composerRuntime.draft,
    refreshDraftAttachments: composerRuntime.refreshDraftAttachments,
    readOnly: sharedReadonly,
    activeGenerationId,
    cancelingGenerationId,
    loadError,
    fileUploadPolicy: headerControls.fileUploadPolicy,
    ensurePendingFilesUploaded: composerRuntime.ensurePendingFilesUploaded,
    addPendingFilesToCollection: composerRuntime.addPendingFilesToCollection,
    setPendingFileOriginalInCollection: composerRuntime.setPendingFileOriginalInCollection,
    removePendingFileFromCollection: composerRuntime.removePendingFileFromCollection,
    clearPendingFilesCollection: composerRuntime.clearPendingFilesCollection,
    refreshChat: () => loadChatSafe({ mode: 'soft', includeSettings: false }),
    waitForConfigSync: headerControls.waitForConfigSync,
  });

  const inspectors = useChatInspectors({
    historyReadOnly: historyReadonly,
    compiledPromptText,
    loadError,
    replaceBranch: messageActions.replaceBranch,
    branchMessageById: messageActions.branchMessageById,
    retryConfigurationWarning: messageActions.retryConfigurationWarning,
    startPolling: composerRuntime.startPolling,
    scrollToLastMessage: scrollToLastMessageIfLayerActive,
    composerPendingFiles: composerRuntime.pendingFiles,
    editPendingFiles: messageActions.editPendingFiles,
    editExistingAttachments: messageActions.editExistingAttachments,
    queueEditPendingFiles: queueRuntime.editPendingFiles,
    queueEditExistingAttachments: queueRuntime.editExistingAttachments,
  });

  const libraryDraft = useChatLibraryDraft({
    chatId,
    readOnly: computed(() => chat.value?.id !== chatId.value || !canEdit.value),
    knowledgeBlocks,
    toolLibrary,
    stackOpen: stackNav.open,
    reloadChat: () => loadChat({ mode: 'soft', restartSettings: true }),
  });

  useOutletStatusPolling({
    scopeId: chatId,
    enabled: computed(() => loaded.value && Boolean(chat.value) && layer.active.value),
    tools: computed(() => {
      const chatToolIds = new Set(libraryDraft.chatToolBindings.value.map((binding) => binding.tool_instance_id));
      return [
        ...contextPanel.activeToolInstances.value,
        ...contextPanel.activeToolBindings.value.flatMap((binding) => binding.tool_instance ? [binding.tool_instance] : []),
        ...toolLibrary.value.filter((tool) => chatToolIds.has(tool.id)),
        ...(ui.rightOpen.value
          ? libraryDraft.bindingOptions.value.flatMap(({ target }) => 'type' in target ? [target] : [])
          : []),
      ];
    }),
  });

  const applySettingsState = (payload: ChatSettingsStatePayload) => {
    counters.value = payload.counters || counters.value;
    promptSources.value = payload.prompt_sources || promptSources.value;
    promptBlocks.value = payload.prompt_blocks || [];
    compiledPromptText.value = payload.compiled_prompt_text || '';

    bots.value = payload.options?.bots || [];
    noBotSortActivityAt.value = payload.options?.no_bot_last_activity_at ?? null;
    llmConfigurations.value = payload.options?.llm_configurations || [];
    knowledgeBlocks.value = payload.options?.knowledge_blocks || [];
    toolLibrary.value = payload.options?.tool_instances || [];
    artifactToolsAvailable.value = payload.artifact_tools_available === true;
    const chatBlocks = payload.chat_blocks || [];
    const chatToolBindings = payload.chat_tool_bindings || [];
    chatBlockCount.value = chatBlocks.length;
    chatToolCount.value = chatToolBindings.length;

    headerControls.hydrate({
      selectedConfig: chat.value?.llm_configuration_id ?? '',
    });
    contextPanel.hydrate({
      activeToolInstances: payload.active_tool_instances || [],
      activeToolBindings: payload.active_tool_bindings || [],
    });
    libraryDraft.hydrate(
      { chatBlocks, chatToolBindings, bindingOptions: payload.binding_options },
      { preserveDraft: true }
    );
  };

  const resetSettingsState = () => {
    counters.value = {
      prompt_token_count: 0,
      history_token_count: 0,
      history_message_count: 0,
    };
    promptSources.value = {
      bot: [],
      chat: [],
      configuration: [],
      user: [],
    };
    promptBlocks.value = [];
    compiledPromptText.value = '';
    bots.value = [];
    noBotSortActivityAt.value = null;
    llmConfigurations.value = [];
    knowledgeBlocks.value = [];
    toolLibrary.value = [];
    artifactToolsAvailable.value = false;
    chatBlockCount.value = 0;
    chatToolCount.value = 0;
    headerControls.resetConfigState();
    contextPanel.hydrate({
      activeToolInstances: [],
      activeToolBindings: [],
    });
    libraryDraft.hydrate({
      chatBlocks: [],
      chatToolBindings: [],
    });
  };

  const markLatestVisibleGenerationSeen = () => {
    if (!layer.active.value || document.visibilityState !== 'visible' || !document.hasFocus()) return;
    const latest = [...branch.value]
      .reverse()
      .find(
        (message) =>
          message.role === 'assistant' &&
          (message.status === 'done' || message.status === 'error') &&
          typeof message.id === 'number'
      );

    if (!latest?.id) return;
    markWebPushGenerationSeen(chatId.value, latest.id, latest.status);
  };

  let chatLoadSeq = 0;
  let chatCoreLoadSeq = 0;
  let chatVisibleLoadSeq = 0;
  let disposed = false;

  const isAbortError = (error: unknown) =>
    error != null &&
    typeof error === 'object' &&
    'name' in error &&
    (error as { name?: unknown }).name === 'AbortError';

  const runChatSettingsLoad = (
    requestedChatId: number,
    isCurrentLoad: () => boolean,
    restart: boolean
  ) => {
    chatSettingsStatus.value = 'loading';
    chatSettingsError.value = '';

    const request = chatSettingsRead.run(
      ({ signal }) =>
        api.get<ChatSettingsStatePayload>(
          `/api/bff/chat-state/${requestedChatId}/settings`,
          {
            showErrorBanner: false,
            retry: false,
            signal,
          }
        ),
      { restart }
    );

    void request
      .then((settingsPayload) => {
        if (!isCurrentLoad()) return;
        applySettingsState(settingsPayload);
        chatSettingsStatus.value = 'ready';
        chatSettingsError.value = '';
      })
      .catch((error) => {
        if (!isCurrentLoad() || isAbortError(error)) return;
        chatSettingsStatus.value = 'error';
        chatSettingsError.value = getApiErrorMessage(
          error,
          'Failed to load chat settings.'
        );
        console.warn('Failed to load secondary chat settings.', error);
      });

    return request;
  };

  const retryChatSettings = () => {
    const requestedChatId = chatId.value;
    const seq = chatLoadSeq;
    if (!requestedChatId) return;
    void runChatSettingsLoad(
      requestedChatId,
      () =>
        !disposed &&
        seq === chatLoadSeq &&
        requestedChatId === chatId.value,
      true
    );
  };

  const refreshVisibleLibrary = () => {
    if (ui.rightOpen.value && loaded.value && chat.value && layer.active.value && chatSettingsStatus.value !== 'loading') {
      retryChatSettings();
    }
  };

  const loadChat = async (opts: { mode?: 'initial' | 'soft'; includeSettings?: boolean; restartSettings?: boolean } = {}) => {
    const mode = opts.mode || 'initial';
    const includeSettings = opts.includeSettings !== false;
    const requestedChatId = chatId.value;
    const seq = mode === 'initial' ? ++chatLoadSeq : chatLoadSeq;
    const coreSeq = ++chatCoreLoadSeq;
    const branchAtRequest = branch.value;
    const generationAtRequest = branch.value.find((message) => message.id === activeGenerationId.value);
    const visibleSeq = mode === 'initial' ? ++chatVisibleLoadSeq : chatVisibleLoadSeq;
    const isCurrentLoad = () =>
      !disposed && seq === chatLoadSeq && requestedChatId === chatId.value;

    if (mode === 'initial') {
      initialChatRead.cancel();
      chatSettingsRead.cancel();
      loaded.value = false;
      chat.value = null;
      resetSettingsState();
      chatSettingsStatus.value = includeSettings ? 'loading' : 'idle';
      chatSettingsError.value = '';
      composerRuntime.stopPolling();
      activeGenerationId.value = null;
      cancelingGenerationId.value = null;
      queuedMessages.value = [];
      forkContext.value = null;
      artifactToolsAvailable.value = false;
      chatBlockCount.value = 0;
      chatToolCount.value = 0;
    }

    const configReadRevision = headerControls.configReadRevision();
    loadError.value = '';
    chatUnavailable.value = false;

    if (includeSettings) {
      void runChatSettingsLoad(
        requestedChatId,
        isCurrentLoad,
        mode === 'initial' || opts.restartSettings === true
      );
    }

    try {
      const requestCoreState = ({ signal }: { signal: AbortSignal }) =>
        api.get<ChatStatePayload>(`/api/bff/chat-state/${requestedChatId}`, {
          showErrorBanner: false,
          retry: false,
          signal,
        });
      const payload =
        mode === 'initial'
          ? await initialChatRead.run(requestCoreState, { restart: true })
          : await api.get<ChatStatePayload>(`/api/bff/chat-state/${requestedChatId}`, {
              showErrorBanner: false,
            });

      if (!isCurrentLoad() || coreSeq !== chatCoreLoadSeq) return;
      if (mode === 'soft') {
        // A branch mutation or a newer full reload owns the replacement history.
        if (branch.value !== branchAtRequest) return;
        const generation = branch.value.find((message) => message.id === generationAtRequest?.id);
        if (generationAtRequest && generation && (
          generation.status !== generationAtRequest.status ||
          generation.working?.latest_step_id !== generationAtRequest.working?.latest_step_id ||
          generation.working?.latest_step_sequence !== generationAtRequest.working?.latest_step_sequence ||
          generation.working?.latest_step_status !== generationAtRequest.working?.latest_step_status
        )) {
          // Polling crossed a step/commit boundary while this snapshot was loading.
          // Keep the visible answer and fetch again rather than rolling it back.
          await loadChatSafe({ mode: 'soft', includeSettings: false });
          return;
        }
      }

      const botChanged = chat.value?.id === requestedChatId && chat.value.bot_id !== payload.chat.bot_id;
      chat.value = payload.chat;
      if (botChanged) {
        // Invalidate options even on core-only refreshes and discard drafts targeting the previous bot.
        libraryDraft.clearBindingOptions();
        retryChatSettings();
      }
      headerControls.hydrate({
        selectedConfig: payload.chat?.llm_configuration_id ?? '',
        configReadRevision,
      });
      chatNote.value = payload.chat?.note || '';
      branch.value = payload.branch || [];
      forkContext.value = payload.fork_context || null;
      relations.value = payload.relations || emptyChatRelations();
      replaceQueuedMessages(payload.queued_messages || []);
      chatIdleRevision.value = typeof payload.idle_revision === 'string' ? payload.idle_revision : null;
      composerRuntime.syncServerGenerationState(payload.active_generation_message_id || null);

      loaded.value = true;
      setActiveWebPushChat(requestedChatId);
      readRuntime.receiveSnapshot(payload.chat?.read_state);
      markLatestVisibleGenerationSeen();
      if (layer.active.value && document.visibilityState === 'visible' && document.hasFocus()) {
        closeWebPushNotificationsForChat(requestedChatId);
      }
      startChatIdlePolling();
      if (mode === 'initial' && !contextPanel.hasFocusMessageQuery()) {
        void scrollToLastMessageIfLayerActive();
      }

    } catch (error) {
      if (!isCurrentLoad() || coreSeq !== chatCoreLoadSeq || isAbortError(error)) return;
      if (mode === 'initial') {
        chatSettingsRead.cancel();
        chatSettingsStatus.value = 'idle';
      }
      throw error;
    } finally {
      if (
        mode === 'initial' &&
        visibleSeq === chatVisibleLoadSeq &&
        requestedChatId === chatId.value &&
        !disposed
      ) {
        loaded.value = true;
      }
    }
  };

  const loadChatSafe = async (opts: { mode?: 'initial' | 'soft'; includeSettings?: boolean } = {}) => {
    const mode = opts.mode || 'initial';
    try {
      await loadChat(opts);
    } catch (error) {
      if (mode === 'soft' && chat.value) {
        console.error(error);
        loadError.value = getApiErrorMessage(error, 'Failed to load chat.');
        return;
      }
      chat.value = null;
      branch.value = [];
      forkContext.value = null;
      relations.value = emptyChatRelations();
      queuedMessages.value = [];
      chatIdleRevision.value = null;
      chatBlockCount.value = 0;
      chatToolCount.value = 0;
      if (isHttpError(error) && (error.status === 403 || error.status === 404)) {
        chatUnavailable.value = true;
        loadError.value = '';
      } else {
        console.error(error);
        chatUnavailable.value = false;
        loadError.value = getApiErrorMessage(error, 'Failed to load chat.');
      }
    }
  };

  let serverRefreshTimer: number | null = null;
  useChatServerEvents(({ chatId: changedChatId, kind }) => {
    if (changedChatId !== null && changedChatId !== chatId.value) return;
    void composerRuntime.refreshDraft();
    if (kind === 'draft') return;
    if (serverRefreshTimer !== null) window.clearTimeout(serverRefreshTimer);
    serverRefreshTimer = window.setTimeout(() => {
      serverRefreshTimer = null;
      if (!disposed && loaded.value && chat.value && layer.active.value && document.visibilityState === 'visible') {
        void loadChatSafe({ mode: 'soft', includeSettings: false });
      }
    }, 150);
  });

  const loadInitialChatSafe = async () => {
    await loadChatSafe({ mode: 'initial' });
    if (chatUnavailable.value || !chat.value) return;
    await contextPanel.handleFocusMessage();
  };

  let chatIdlePollTimer: number | null = null;
  let chatIdlePollAbortController: AbortController | null = null;
  let chatIdlePollToken = 0;
  let chatIdlePollingActive = false;
  let chatIdleLastImmediateAt = 0;

  function stopChatIdlePolling() {
    chatIdlePollingActive = false;
    chatIdlePollToken += 1;

    if (chatIdlePollTimer != null) {
      window.clearTimeout(chatIdlePollTimer);
      chatIdlePollTimer = null;
    }

    if (chatIdlePollAbortController) {
      chatIdlePollAbortController.abort();
      chatIdlePollAbortController = null;
    }
  }

  function canRunChatIdleProbe() {
    return (
      loaded.value &&
      Boolean(chat.value) &&
      document.visibilityState === 'visible'
    );
  }

  function chatIdlePollDelay() {
    return activeGenerationId.value != null || hasActiveChildGeneration.value
      ? CHAT_IDLE_ACTIVE_POLL_DELAY_MS
      : CHAT_IDLE_POLL_DELAY_MS;
  }

  function chatIdlePollRetryDelay() {
    return activeGenerationId.value != null || hasActiveChildGeneration.value
      ? CHAT_IDLE_ACTIVE_POLL_RETRY_DELAY_MS
      : CHAT_IDLE_POLL_RETRY_DELAY_MS;
  }

  function chatIdleProbeParams() {
    const params = new URLSearchParams();
    if (chatIdleRevision.value) params.set('revision', chatIdleRevision.value);
    return params;
  }

  async function runChatIdleProbe(signal: AbortSignal) {
    if (!chatId.value || !canRunChatIdleProbe()) return;

    const query = chatIdleProbeParams().toString();
    const suffix = query ? `?${query}` : '';
    const payload = await api.get<ChatIdleStatePayload | undefined>(
      `/api/bff/chat-state/${chatId.value}/idle-state${suffix}`,
      {
        signal,
        showErrorBanner: false,
      }
    );

    if (!payload || signal.aborted) return;

    // Only an applied full state acknowledges the revision. Skipped/failed loads retry.
    await loadChatSafe({ mode: 'soft', includeSettings: false });
  }

  function startChatIdlePolling(opts: { immediate?: boolean; throttle?: boolean } = {}) {
    if (chatIdlePollingActive) return;

    chatIdlePollingActive = true;
    const token = ++chatIdlePollToken;

    const scheduleNext = (delayMs: number) => {
      if (!chatIdlePollingActive || chatIdlePollToken !== token) return;
      chatIdlePollTimer = window.setTimeout(() => {
        void tick();
      }, delayMs);
    };

    const tick = async () => {
      if (!chatIdlePollingActive || chatIdlePollToken !== token) return;

      const controller = new AbortController();
      chatIdlePollAbortController = controller;

      try {
        await runChatIdleProbe(controller.signal);
        if (!chatIdlePollingActive || chatIdlePollToken !== token) return;
        scheduleNext(chatIdlePollDelay());
      } catch (error) {
        if (!chatIdlePollingActive || chatIdlePollToken !== token) return;
        if (error instanceof DOMException && error.name === 'AbortError') return;
        console.warn('Failed to refresh chat while idle polling.', error);
        scheduleNext(chatIdlePollRetryDelay());
      } finally {
        if (chatIdlePollAbortController === controller) {
          chatIdlePollAbortController = null;
        }
      }
    };

    if (opts.immediate) {
      const now = Date.now();
      if (!opts.throttle || now - chatIdleLastImmediateAt >= CHAT_IDLE_IMMEDIATE_THROTTLE_MS) {
        chatIdleLastImmediateAt = now;
        void tick();
        return;
      }
    }

    scheduleNext(chatIdlePollDelay());
  }

  function restartChatIdlePolling(opts: { immediate?: boolean; throttle?: boolean } = {}) {
    stopChatIdlePolling();
    startChatIdlePolling(opts);
  }

  function handleChatIdleVisibilityChange() {
    if (document.visibilityState !== 'visible') {
      stopChatIdlePolling();
      return;
    }

    restartChatIdlePolling({ immediate: true, throttle: true });
    refreshVisibleLibrary();
  }

  function handleChatIdlePageShow() {
    restartChatIdlePolling({ immediate: true, throttle: true });
  }

  function handleChatIdleFocus() {
    if (document.visibilityState !== 'visible') return;
    restartChatIdlePolling({ immediate: true, throttle: true });
  }

  const normalizeNumberIds = (ids: unknown): number[] =>
    Array.isArray(ids)
      ? ids.filter((id): id is number => typeof id === 'number' && Number.isInteger(id) && id > 0)
      : [];

  const applyShareState = (state: ChatShareState) => {
    sharedGroupIds.value = normalizeNumberIds(state.group_ids);
    const eligibility = Array.isArray(state.group_eligibility) ? state.group_eligibility : [];
    shareDisabledGroupIds.value = eligibility
      .filter((item) => !item.eligible)
      .map((item) => item.id)
      .filter((id) => Number.isInteger(id) && id > 0);
    shareDisabledGroupReasons.value = Object.fromEntries(
      eligibility
        .filter((item) => !item.eligible && item.disabled_reason)
        .map((item) => [item.id, String(item.disabled_reason)])
    );
  };

  const openShareModal = async () => {
    if (!canEdit.value || !chatId.value || shareLoading.value) return;
    ui.closeMenu();
    exportHtmlError.value = '';
    shareModalOpen.value = true;
    shareLoading.value = true;
    try {
      const [groupsPayload, state] = await Promise.all([
        api.get<{ groups: Group[] }>('/api/bff/me/groups'),
        api.get<ChatShareState>(`/api/bff/chat-shares/${chatId.value}`),
      ]);
      shareGroups.value = groupsPayload.groups || [];
      applyShareState(state || {});
    } catch (error) {
      console.error(error);
      loadError.value = error instanceof Error ? error.message : 'Failed to load sharing settings.';
    } finally {
      shareLoading.value = false;
    }
  };

  const exportChatHtml = async () => {
    if (!canEdit.value || !chatId.value || exportHtmlSaving.value) return;
    exportHtmlSaving.value = true;
    exportHtmlError.value = '';
    try {
      const payload = await api.get<ChatExportPayload>(`/api/bff/chat-state/${chatId.value}/export`, {
        timeoutMs: null,
      });
      const exported = await buildChatHtmlExport(payload);
      await saveBlobAsFile(exported.blob, exported.filename, 'text/html;charset=utf-8');
    } catch (error) {
      if (!isFileSaveAbort(error)) {
        console.error(error);
        exportHtmlError.value = getApiErrorMessage(error, translate('Failed to export chat.'));
      }
    } finally {
      exportHtmlSaving.value = false;
    }
  };

  const saveShareGroups = async (groupIds: number[]) => {
    if (!canEdit.value || !chatId.value || shareSaving.value) return;
    shareSaving.value = true;
    try {
      const state = await api.put<ChatShareState>(`/api/bff/chat-shares/${chatId.value}`, {
        group_ids: groupIds,
      });
      applyShareState(state || {});
      shareModalOpen.value = false;
      await loadChatSafe({ mode: 'soft' });
    } catch (error) {
      console.error(error);
      window.alert(error instanceof Error ? error.message : 'Failed to save sharing settings.');
    } finally {
      shareSaving.value = false;
    }
  };

  const continueConversation = async () => {
    if (!sharedReadonly.value || chat.value?.history_read_only === true || !chatId.value || continuingConversation.value) return;
    continuingConversation.value = true;
    try {
      const nextId = await continueChatRecord(chatId.value);
      await navigateToChat(nextId, { focusComposer: '1' });
    } catch (error) {
      console.error(error);
      window.alert(getApiErrorMessage(error, 'Failed to continue conversation.'));
    } finally {
      continuingConversation.value = false;
    }
  };

  const handoffChat = async () => {
    if (!chatId.value || handoffDisabled.value) return;
    handoffPending.value = true;
    ui.closeMenu();

    try {
      const payload = await api.post<{ branch: ChatBranchMessage[]; generation: { message_id: number } }>(
        `/api/bff/chat-generation/${chatId.value}/handoff`,
        {}
      );
      branch.value = payload.branch || [];
      const messageId = payload.generation?.message_id;
      if (!messageId) throw new Error('Missing generation message id');
      await composerRuntime.startPolling(messageId);
      await loadChatSafe({ mode: 'soft', includeSettings: false });
    } catch (error) {
      console.error(error);
      window.alert(getApiErrorMessage(error, 'Failed to compact chat context.'));
    } finally {
      handoffPending.value = false;
    }
  };

  const backToChats = async () => {
    await goToChats();
  };

  watch(
    () => activeGenerationId.value,
    (messageId, previousMessageId) => {
      if (messageId == null || previousMessageId != null) return;
      restartChatIdlePolling({ immediate: true, throttle: true });
    }
  );

  watch(
    () => [ui.leftOpen.value, ui.rightOpen.value, ui.leftTab.value],
    () => ui.persistPanelState(),
    { deep: false }
  );

  watch(ui.rightOpen, refreshVisibleLibrary);

  watch(
    () => chatId.value,
    () => {
      if (!chatId.value) return;
      setActiveWebPushChat(chatId.value);
      stopChatIdlePolling();
      chatIdleRevision.value = null;
      artifactToolsAvailable.value = false;
      contextPanel.resetForChatChange();
      void loadInitialChatSafe();
    }
  );

  watch(
    () => [layer.active.value, loaded.value] as const,
    ([active, isLoaded], previous) => {
      if (!chatId.value) return;
      if (!active || !isLoaded) return;
      const wasActive = previous?.[0];
      if (wasActive !== false) return;
      void loadChatSafe({ mode: 'soft' });
    },
    { immediate: true }
  );

  const handleKeyNavigation = (event: KeyboardEvent) => {
    if (event.key === 'Escape') {
      if (ui.menuOpen.value) ui.closeMenu();
      if (ui.isMobile.value && (ui.leftOpen.value || ui.rightOpen.value)) ui.closeOverlays();
    }
  };

  onMounted(() => {
    ui.restorePanelState();
    ui.mountListeners(handleKeyNavigation);
    document.addEventListener('visibilitychange', composerRuntime.handleVisibilityChange);
    document.addEventListener('visibilitychange', handleChatIdleVisibilityChange);
    window.addEventListener('pageshow', composerRuntime.handlePageShow);
    window.addEventListener('pageshow', handleChatIdlePageShow);
    window.addEventListener('focus', composerRuntime.handleFocus);
    window.addEventListener('focus', handleChatIdleFocus);
    if (chatId.value) {
      setActiveWebPushChat(chatId.value);
      void loadInitialChatSafe();
    }
  });

  onBeforeUnmount(() => {
    if (serverRefreshTimer !== null) window.clearTimeout(serverRefreshTimer);
    disposed = true;
    chatLoadSeq += 1;
    chatVisibleLoadSeq += 1;
    initialChatRead.cancel();
    chatSettingsRead.cancel();
    clearActiveWebPushChat();
    stopChatIdlePolling();
    void composerRuntime.dispose();
    void messageActions.dispose();
    void queueRuntime.dispose();
    contextPanel.dispose();
    inspectors.dispose();
    document.removeEventListener('visibilitychange', composerRuntime.handleVisibilityChange);
    document.removeEventListener('visibilitychange', handleChatIdleVisibilityChange);
    window.removeEventListener('pageshow', composerRuntime.handlePageShow);
    window.removeEventListener('pageshow', handleChatIdlePageShow);
    window.removeEventListener('focus', composerRuntime.handleFocus);
    window.removeEventListener('focus', handleChatIdleFocus);
    ui.unmountListeners();
  });

  return {
    loaded,
    loadError,
    retryLoadChat: loadInitialChatSafe,
    retryChatSettings,
    chatSettingsStatus,
    chatSettingsError,
    chatSettingsReady,
    chatUnavailable,
    chat,
    chatNote,
    chatReadState: readRuntime.state,
    readStateBusy: readRuntime.busy,
    chatIsUnread: readRuntime.isUnread,
    archiveChat,
    unarchiveChat: () => changeReadState(readRuntime.unarchive),
    chatIsSnoozed: readRuntime.isSnoozed,
    snoozeOpen,
    markChatRead: () => changeReadState(readRuntime.markRead),
    markChatUnread: () => changeReadState(readRuntime.markUnread),
    unsnoozeChat: () => changeReadState(readRuntime.unsnooze),
    openSnooze: () => { ui.closeMenu(); snoozeOpen.value = true; },
    snoozeChat,
    canEdit,
    sharedReadonly,
    historyReadonly,
    forkContext,
    branch,
    parentRelation,
    parentRelationBanner,
    fallbackChildRelations,
    childRelationsForMessage,
    positionedForkRelationsForMessage,
    positionedParentForkRelationForMessage,
    trailingChildRelationsForMessage,
    counters,
    bots,
    llmConfigurations,
    knowledgeBlocks,
    selectableConfigs: headerControls.selectableConfigs,
    defaultConfig: headerControls.defaultConfig,
    regularSelectableConfigs: headerControls.regularSelectableConfigs,
    moreConfigs: headerControls.moreConfigs,
    selectedConfig: headerControls.selectedConfig,
    appliedConfig: headerControls.appliedConfig,
    configSyncStatus: headerControls.configSyncStatus,
    configSyncError: headerControls.configSyncError,
    isConfigSyncPending: headerControls.isConfigSyncPending,
    selectedDisabledConfig: headerControls.selectedDisabledConfig,
    selectedDisabledConfigReason: headerControls.selectedDisabledConfigReason,
    configLabel: headerControls.configLabel,
    generationConfigMismatchLabel: headerControls.generationConfigMismatchLabel,
    activeGenerationConfigMismatchLabel: headerControls.activeGenerationConfigMismatchLabel,
    menuOpen: ui.menuOpen,
    menuStyle: ui.menuStyle,
    currentBotId: headerControls.currentBotId,
    currentBotName: headerControls.currentBotName,
    chatBaseTitle: headerControls.chatBaseTitle,
    chatFullTitle: headerControls.chatFullTitle,
    canAttachFiles: headerControls.canAttachFiles,
    fileInputAccept: headerControls.fileInputAccept,
    fileAttachTitle: headerControls.fileAttachTitle,
    fileDropHint: headerControls.fileDropHint,
    leftOpen: ui.leftOpen,
    rightOpen: ui.rightOpen,
    leftTab: ui.leftTab,
    isMobile: ui.isMobile,
    gridColumns: ui.gridColumns,
    toggleMenu: ui.toggleMenu,
    setMenuRef,
    setMenuAnchorRef,
    setMenuButtonRef,
    openConfigEditor: headerControls.openConfigEditor,
    openBotEditor: headerControls.openBotEditor,
    openShareModal,
    shareModalOpen,
    shareGroups,
    sharedGroupIds,
    shareDisabledGroupIds,
    shareDisabledGroupReasons,
    shareLoading,
    shareSaving,
    saveShareGroups,
    exportHtmlSaving,
    exportHtmlError,
    exportChatHtml,
    continuingConversation,
    continueConversation,
    handoffPending,
    handoffDisabled,
    handoffChat,
    chatsReturnTarget,
    openChat: navigateToChat,
    backToChats,
    closeOverlays: ui.closeOverlays,
    promptTokenCount: contextPanel.promptTokenCount,
    historyTokenCount: contextPanel.historyTokenCount,
    totalTokenCount: contextPanel.totalTokenCount,
    showContextUsageIndicator: contextPanel.showContextUsageIndicator,
    contextUsagePercentRounded: contextPanel.contextUsagePercentRounded,
    contextUsageTitle: contextPanel.contextUsageTitle,
    isContextSoftLimitReached: contextPanel.isContextSoftLimitReached,
    contextUsagePercent: contextPanel.contextUsagePercent,
    isAgentHistoryMode: contextPanel.isAgentHistoryMode,
    agentContextTokenCount: contextPanel.agentContextTokenCount,
    branchSearchTerm: contextPanel.branchSearchTerm,
    branchSearchOrdered: contextPanel.branchSearchOrdered,
    submitBranchSearch: contextPanel.submitBranchSearch,
    hasBranchSearch: contextPanel.hasBranchSearch,
    branchSearchLoading: contextPanel.branchSearchLoading,
    branchSearchError: contextPanel.branchSearchError,
    branchSearchResults: contextPanel.branchSearchResults,
    linkedBlocks: contextPanel.linkedBlocks,
    SOURCE_LABELS,
    botToolsLoading: contextPanel.botToolsLoading,
    botToolsError: contextPanel.botToolsError,
    activeToolInstances: contextPanel.activeToolInstances,
    activeToolBindings: contextPanel.activeToolBindings,
    formatStepMetric: contextPanel.formatStepMetric,
    searchHitMeta: contextPanel.searchHitMeta,
    messageMetaLabel: contextPanel.messageMetaLabel,
    messagePrimaryText: messageActions.messagePrimaryText,
    preview: contextPanel.preview,
    hasBlockVersion: contextPanel.hasBlockVersion,
    formatBlockVersion: contextPanel.formatBlockVersion,
    handleBranchItemClick: contextPanel.handleBranchItemClick,
    handleSearchResultClick: contextPanel.handleSearchResultClick,
    switchBranchHandler: messageActions.switchBranchHandler,
    activateBranchHandler: messageActions.activateBranchHandler,
    openContextBlockEditor: contextPanel.openContextBlockEditor,
    openContextToolEditor: contextPanel.openContextToolEditor,
    chatWindowRef: contextPanel.chatWindowRef,
    setMessageRef: contextPanel.setMessageRef,
    copiedMessageId: messageActions.copiedMessageId,
    copiedAllMessageId: messageActions.copiedAllMessageId,
    retryingMessageId: messageActions.retryingMessageId,
    branchingAssistantId: messageActions.branchingAssistantId,
    branchingNewChatMessageId: messageActions.branchingNewChatMessageId,
    movingBranchToNewChatMessageId: messageActions.movingBranchToNewChatMessageId,
    isBookmarkingMessage: messageActions.isBookmarkingMessage,
    isWorkingOpen: messageActions.isWorkingOpen,
    workingStateFor: messageActions.workingStateFor,
    toggleWorking: messageActions.toggleWorking,
    selectWorkingStep: messageActions.selectWorkingStep,
    canDeleteMessage: messageActions.canDeleteMessage,
    deleteMessageTitle: messageActions.deleteMessageTitle,
    copyMessage: messageActions.copyMessage,
    toggleBookmark: messageActions.toggleBookmark,
    startEdit: messageActions.startEdit,
    startBranch: messageActions.startBranch,
    startBranchToNewChat: messageActions.startBranchToNewChat,
    moveBranchToNewChat: messageActions.moveBranchToNewChat,
    retryLastStep: messageActions.retryLastStep,
    confirmAndDeleteMessage: messageActions.confirmAndDeleteMessage,
    draft: composerRuntime.draft,
    draftStatusLabel: composerRuntime.draftStatusLabel,
    draftProblem: composerRuntime.draftProblem,
    draftConflict: composerRuntime.draftConflict,
    retryDraft: composerRuntime.retryDraft,
    resolveDraft: composerRuntime.resolveDraft,
    pendingFiles: composerRuntime.pendingFiles,
    attachmentError: composerRuntime.attachmentError,
    addPendingFiles: composerRuntime.addPendingFiles,
    onPendingFilesSelected: composerRuntime.onPendingFilesSelected,
    removePendingFile: composerRuntime.removePendingFile,
    retryPendingFile: composerRuntime.retryPendingFile,
    setPendingFileOriginal: composerRuntime.setPendingFileOriginal,
    sending: composerRuntime.sending,
    steeringGenerationId: composerRuntime.steeringGenerationId,
    hasSendPayload: composerRuntime.hasSendPayload,
    hasFollowUpBacklog: composerRuntime.hasFollowUpBacklog,
    canSteerGeneration: composerRuntime.canSteerGeneration,
    sendButtonLabel: composerRuntime.sendButtonLabel,
    queueButtonLabel: composerRuntime.queueButtonLabel,
    cancelButtonLabel: composerRuntime.cancelButtonLabel,
    steerButtonLabel: composerRuntime.steerButtonLabel,
    activeGenerationId,
    cancelingGenerationId,
    generationPollReconnecting: composerRuntime.generationPollReconnecting,
    handleCancelPointerDown: composerRuntime.handleCancelPointerDown,
    sendMessage: composerRuntime.sendMessage,
    queueMessage: composerRuntime.queueMessage,
    continueGeneration: composerRuntime.continueGeneration,
    steerGeneration: composerRuntime.steerGeneration,
    submitComposer: composerRuntime.submitComposer,
    cancelActiveGeneration: composerRuntime.cancelActiveGeneration,
    queuedMessages: queueRuntime.visibleQueuedMessages,
    queuedFollowUpHeadId: queueRuntime.headFollowUpId,
    queueActionId: queueRuntime.queueActionId,
    editingQueuedMessage: queueRuntime.editingQueuedMessage,
    queuedEditContents: queueRuntime.editContents,
    queuedEditExistingAttachments: queueRuntime.editExistingAttachments,
    queuedEditPendingFiles: queueRuntime.editPendingFiles,
    queuedEditError: queueRuntime.editError,
    savingQueuedEdit: queueRuntime.savingEdit,
    startQueuedEdit: queueRuntime.startEdit,
    cancelQueuedEdit: queueRuntime.cancelEdit,
    addQueuedEditPendingFiles: queueRuntime.addEditPendingFiles,
    removeQueuedEditPendingFile: queueRuntime.removeEditPendingFile,
    setQueuedEditPendingFileOriginal: queueRuntime.setEditPendingFileOriginal,
    removeQueuedEditExistingAttachment: queueRuntime.removeEditExistingAttachment,
    saveQueuedEdit: queueRuntime.saveEdit,
    removeFromQueue: queueRuntime.removeFromQueue,
    sendNextQueuedMessage: queueRuntime.sendNext,
    deliverQueuedSteeringNow: queueRuntime.deliverNow,
    editingMessage: messageActions.editingMessage,
    modalMode: messageActions.modalMode,
    branchConfigId: messageActions.branchConfigId,
    branchStartGeneration: messageActions.branchStartGeneration,
    editModalAttachmentsEnabled: messageActions.editAttachmentsEnabled,
    editModalAttachmentAccept: messageActions.editAttachmentAccept,
    editModalAttachmentHelp: messageActions.editAttachmentHelp,
    editModalError: messageActions.editErrorText,
    editContents: messageActions.editContents,
    editExistingAttachments: messageActions.editExistingAttachments,
    editPendingFiles: messageActions.editPendingFiles,
    editError: messageActions.editError,
    editAttachmentHelp: headerControls.fileAttachTitle,
    savingEdit: messageActions.savingEdit,
    editSaveLabel: messageActions.editSaveLabel,
    cancelEdit: messageActions.cancelEdit,
    addEditPendingFiles: messageActions.addEditPendingFiles,
    removeEditPendingFile: messageActions.removeEditPendingFile,
    setEditPendingFileOriginal: messageActions.setEditPendingFileOriginal,
    removeEditExistingAttachment: messageActions.removeEditExistingAttachment,
    saveEdit: messageActions.saveEdit,
    promptModalOpen: inspectors.promptModalOpen,
    promptLoading: inspectors.promptLoading,
    promptError: inspectors.promptError,
    promptText: inspectors.promptText,
    openPromptModal: inspectors.openPromptModal,
    closePromptModal: inspectors.closePromptModal,
    noteModalOpen: headerControls.noteModalOpen,
    noteModalValue: headerControls.noteModalValue,
    savingNote: headerControls.savingNote,
    openNoteModal: headerControls.openNoteModal,
    closeNoteModal: headerControls.closeNoteModal,
    saveNote: headerControls.saveNote,
    stepDetailsOpen: inspectors.stepDetailsOpen,
    stepDetailsStep: inspectors.stepDetailsStep,
    stepDetailsMessageId: inspectors.stepDetailsMessageId,
    stepDetailsMessageStatus: inspectors.stepDetailsMessageStatus,
    stepDetailsShowBilling: inspectors.stepDetailsShowBilling,
    stepDetailsShowResponse: inspectors.stepDetailsShowResponse,
    stepDetailsRetryFromStepPending: inspectors.stepDetailsRetryFromStepPending,
    stepDetailsRequestLoading: inspectors.stepDetailsRequestLoading,
    stepDetailsRequestError: inspectors.stepDetailsRequestError,
    stepDetailsRequestPayload: inspectors.stepDetailsRequestPayload,
    stepDetailsResponseLoading: inspectors.stepDetailsResponseLoading,
    stepDetailsResponseError: inspectors.stepDetailsResponseError,
    stepDetailsResponsePayload: inspectors.stepDetailsResponsePayload,
    messageStatsOpen: inspectors.messageStatsOpen,
    messageStats: inspectors.messageStats,
    messageSubchatStats: inspectors.messageSubchatStats,
    openStepDetails: inspectors.openStepDetails,
    closeStepDetails: inspectors.closeStepDetails,
    openMessageStats: inspectors.openMessageStats,
    closeMessageStats: inspectors.closeMessageStats,
    retryFromStep: inspectors.retryFromStep,
    contentFullOpen: inspectors.contentFullOpen,
    contentFullTitle: inspectors.contentFullTitle,
    contentFullLoading: inspectors.contentFullLoading,
    contentFullError: inspectors.contentFullError,
    contentFullText: inspectors.contentFullText,
    openContentFull: inspectors.openContentFull,
    closeContentFull: inspectors.closeContentFull,
    attachmentPreviewOpen: inspectors.attachmentPreviewOpen,
    attachmentPreviewTitle: inspectors.attachmentPreviewTitle,
    attachmentPreviewUrl: inspectors.attachmentPreviewUrl,
    attachmentPreviewKind: inspectors.attachmentPreviewKind,
    attachmentPreviewLoading: inspectors.attachmentPreviewLoading,
    attachmentPreviewDownloadPending: inspectors.attachmentPreviewDownloadPending,
    attachmentPreviewError: inspectors.attachmentPreviewError,
    attachmentPreviewText: inspectors.attachmentPreviewText,
    attachmentPreviewFile: inspectors.attachmentPreviewFile,
    attachmentPreviewCanNavigate: inspectors.attachmentPreviewCanNavigate,
    openAttachmentPreview: inspectors.openAttachmentPreview,
    openPendingAttachmentPreview: inspectors.openPendingAttachmentPreview,
    openExistingAttachmentPreview: inspectors.openExistingAttachmentPreview,
    showPreviousAttachmentPreview: inspectors.showPreviousAttachmentPreview,
    showNextAttachmentPreview: inspectors.showNextAttachmentPreview,
    downloadAttachmentPreview: inspectors.downloadAttachmentPreview,
    closeAttachmentPreview: inspectors.closeAttachmentPreview,
    botModalOpen: headerControls.botModalOpen,
    botModalValue: headerControls.botModalValue,
    savingBot: headerControls.savingBot,
    openBotModal: headerControls.openBotModal,
    closeBotModal: headerControls.closeBotModal,
    saveBotSelection: headerControls.saveBotSelection,
    creatingChat: headerControls.creatingChat,
    newChatModalOpen: headerControls.newChatModalOpen,
    newChatBotValue: headerControls.newChatBotValue,
    botSelectionOptions: headerControls.botSelectionOptions,
    createChatBotOptions: headerControls.createChatBotOptions,
    openNewChatModal: headerControls.openNewChatModal,
    closeNewChatModal: headerControls.closeNewChatModal,
    createChat: headerControls.createChat,
    deleting: ui.deleting,
    removeChat: headerControls.removeChat,
    chatTabDirty: libraryDraft.chatTabDirty,
    savingChatChanges: libraryDraft.savingChatChanges,
    bindingOptions: libraryDraft.bindingOptions,
    setBindingOverride: libraryDraft.setBindingOverride,
    chatBlocks: libraryDraft.chatBlocks,
    chatToolBindings: libraryDraft.chatToolBindings,
    toolLibrary,
    newChatToolInstanceIds: libraryDraft.newChatToolInstanceIds,
    chatBlockName: libraryDraft.chatBlockName,
    chatBlockImage: libraryDraft.chatBlockImage,
    chatBlockVersion: libraryDraft.chatBlockVersion,
    chatBlockTokenCount: libraryDraft.chatBlockTokenCount,
    chatBlockMeta: libraryDraft.chatBlockMeta,
    toolLabel: libraryDraft.toolLabel,
    toolTypeLabel: libraryDraft.toolTypeLabel,
    toolIsOutlet: libraryDraft.toolIsOutlet,
    toolIsOnline: libraryDraft.toolIsOnline,
    saveChatChanges: libraryDraft.saveChatChanges,
    cancelChatChanges: libraryDraft.cancelChatChanges,
    openChatBlocksPicker: libraryDraft.openChatBlocksPicker,
    openNewBlock: libraryDraft.openNewBlock,
    openChatBlockEditor: libraryDraft.openChatBlockEditor,
    openChatToolEditor: libraryDraft.openChatToolEditor,
    addChatToolBinding: libraryDraft.addChatToolBinding,
    moveChatBlock: libraryDraft.moveChatBlock,
    moveChatToolBinding: libraryDraft.moveChatToolBinding,
    removeChatBlock: libraryDraft.removeChatBlock,
    removeChatToolBinding: libraryDraft.removeChatToolBinding,
    setChatBlockEnabled: libraryDraft.setChatBlockEnabled,
    setChatToolBindingEnabled: libraryDraft.setChatToolBindingEnabled,
    chatBlocksPickerOpen: libraryDraft.chatBlocksPickerOpen,
    chatBlocksPickerSelection: libraryDraft.chatBlocksPickerSelection,
    linkedChatBlockIds: libraryDraft.linkedChatBlockIds,
    addChatBlocks: libraryDraft.addChatBlocks,
    compiledPromptText,
    updateConfig: headerControls.updateConfig,
  };
}
