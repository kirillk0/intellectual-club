import { computed, ref, watch, type ComputedRef, type Ref } from 'vue';

import { api, getApiErrorMessage } from '@/api/client';
import { translate } from '@/i18n';
import {
  createPendingChatFiles,
  describeChatUploadPolicy,
  mapContentToExistingAttachment,
  overallPendingUploadProgress,
  pendingFileUploadTarget,
  validateFilesForChatUpload,
  validatePendingFilesForChatUpload,
  type ChatUploadPolicy,
  type ExistingChatAttachment,
  type PendingChatFile,
} from '@/features/chat/attachments';
import {
  buildMessageUpdatePayload,
  buildSendPayload,
  type PollResponse,
  type WorkingPayload,
} from '@/features/chat/model/chatViewModel.shared';
import { publishChatChange } from '@/features/chat/chatEvents';
import {
  fullChatMessageText,
  isSteeringContentPart,
  isHandoffContextItemType,
  primaryChatMessageText,
  sortedChatMessageContentParts,
} from '@/features/chat/model/chatMessageContent';
import type { ChatUploadSessionOptions } from '@/features/chat/upload';
import { messageDisplayText } from '@/utils/chatItemText';
import { copyTextWithFallback } from '@/utils/clipboard';
import type { Chat, ChatBranchMessage, ChatMessageStep } from '@/types/api';

type ScrollToLastMessage = (opts?: {
  behavior?: ScrollBehavior;
  block?: ScrollLogicalPosition;
}) => Promise<void> | void;

type Params = {
  chatId: ComputedRef<number>;
  chat: Ref<Chat | null>;
  readOnly: ComputedRef<boolean>;
  historyReadOnly?: ComputedRef<boolean>;
  branch: Ref<ChatBranchMessage[]>;
  selectedConfig: Ref<number | ''>;
  fileUploadPolicy: ComputedRef<ChatUploadPolicy>;
  // Upload policy of this chat with another configuration; used by the branch dialog.
  uploadPolicyForConfig?: (configId: number) => ChatUploadPolicy;
  waitForConfigSync: (timeoutMs?: number) => Promise<boolean>;
  messageConfigLabel: (configId?: number | null, snapshot?: string | null) => string;
  startPolling: (messageId: number) => Promise<void>;
  scrollToLastMessage: ScrollToLastMessage;
  ensurePendingFilesUploaded: (
    filesRef: Ref<PendingChatFile[]>,
    fileIds?: ReadonlySet<string>,
    options?: ChatUploadSessionOptions
  ) => Promise<string[]>;
  removePendingFileFromCollection: (filesRef: Ref<PendingChatFile[]>, id: string) => Promise<void>;
  clearPendingFilesCollection: (filesRef: Ref<PendingChatFile[]>) => Promise<void>;
  // Validates and adds files, preparing images for upload; without it files are added untouched.
  addPendingFilesToCollection?: (
    filesRef: Ref<PendingChatFile[]>,
    files: File[],
    policy: ChatUploadPolicy,
    setError: (error: string) => void
  ) => void;
  setPendingFileOriginalInCollection?: (filesRef: Ref<PendingChatFile[]>, id: string, keepOriginal: boolean) => void;
  pushChatRoute: (chatId: number) => Promise<void> | void;
  afterBranchSwitched?: () => void;
  // Applies a chat configuration the server switched as part of an in-chat branch.
  applyServerConfiguration?: (configId: number | null) => Promise<void> | void;
};

type EditModalMode = 'edit' | 'branch' | 'branch_new_chat';

type InChatBranchPayload = {
  branch: ChatBranchMessage[];
  chat?: Chat | null;
  generation?: { message_id: number } | null;
};

type NewChatBranchPayload = {
  chat: Chat;
  generation?: { message_id: number } | null;
};

const CONFIG_SYNC_PENDING_MESSAGE =
  'Configuration change is still syncing. Please wait before starting a new generation.';

export type OpenWorkingState = {
  messageId: number;
  steps: ChatMessageStep[];
  selectedStepId: number | null;
  selectedStep: ChatMessageStep | null;
  revision?: string;
  open: boolean;
  loading: boolean;
  error: string;
};

export function useChatMessageActions(params: Params) {
  const historyReadOnly = computed(() => params.readOnly.value || params.historyReadOnly?.value === true);
  const copiedMessageId = ref<number | null>(null);
  const copiedAllMessageId = ref<number | null>(null);
  const retryingMessageId = ref<number | null>(null);
  const branchingAssistantId = ref<number | null>(null);
  const branchingNewChatMessageId = ref<number | null>(null);
  const movingBranchToNewChatMessageId = ref<number | null>(null);
  const deletingMessageId = ref<number | null>(null);
  const bookmarkingMessageIds = ref<Set<number>>(new Set());
  const openWorking = ref<OpenWorkingState | null>(null);
  let workingLoadVersion = 0;
  let copyStateResetTimer: number | null = null;

  const editingMessage = ref<ChatBranchMessage | null>(null);
  const modalMode = ref<EditModalMode>('edit');
  const editContentIds = ref<number[]>([]);
  const editContents = ref<string[]>([]);
  const editExistingAttachments = ref<ExistingChatAttachment[]>([]);
  const editRemovedAttachmentIds = ref<number[]>([]);
  const editPendingFiles = ref<PendingChatFile[]>([]);
  const editError = ref('');
  const savingEdit = ref(false);

  // Options of the user-message branch dialog: the configuration of the resulting
  // chat and whether the branch starts a generation right away.
  const branchConfigId = ref<number | ''>('');
  const branchStartGeneration = ref(true);

  // The configuration a branch is explicitly sent with; null keeps the chat configuration.
  const branchConfigOverride = computed(() =>
    modalMode.value !== 'edit' && typeof branchConfigId.value === 'number' && branchConfigId.value > 0
      ? branchConfigId.value
      : null
  );

  // Attachments of the dialog follow the configuration the message is sent with.
  const editUploadPolicy = computed(() => {
    const configId = branchConfigOverride.value;
    return configId && params.uploadPolicyForConfig
      ? params.uploadPolicyForConfig(configId)
      : params.fileUploadPolicy.value;
  });
  const editAttachmentsEnabled = computed(() => !historyReadOnly.value && editUploadPolicy.value.allowsFiles);
  const editAttachmentAccept = computed(() => editUploadPolicy.value.accept);
  const editAttachmentHelp = computed(() => describeChatUploadPolicy(editUploadPolicy.value));
  // Files added under a more permissive configuration block saving until removed.
  const editAttachmentPolicyError = computed(
    () => validatePendingFilesForChatUpload(editPendingFiles.value, editUploadPolicy.value)[0] || ''
  );
  const editErrorText = computed(() => editAttachmentPolicyError.value || editError.value);

  const editSaveLabel = computed(() => {
    if (!savingEdit.value) {
      if (modalMode.value === 'branch_new_chat') return 'Branch to new chat';
      return modalMode.value === 'branch' ? 'Branch' : 'Save';
    }

    const uploadProgress = overallPendingUploadProgress(editPendingFiles.value);
    if (uploadProgress.active) {
      return `Uploading… ${Math.max(1, Math.round(uploadProgress.progress * 100))}%`;
    }

    if (editPendingFiles.value.some((file) => pendingFileUploadTarget(file) === null)) {
      return translate('Preparing attachments…');
    }

    if (modalMode.value === 'branch_new_chat') return 'Branching to new chat…';
    return modalMode.value === 'branch' ? 'Branching…' : 'Saving…';
  });

  const errorMessage = (error: unknown, fallback: string) => getApiErrorMessage(error, fallback);
  const confirm = (message: string) => window.confirm(message);
  const alert = (message: string) => window.alert(message);

  const messagePrimaryText = (msg: ChatBranchMessage) =>
    messageDisplayText(msg.role, primaryChatMessageText(msg), msg.status === 'generating');

  const copyMessage = async (msg: ChatBranchMessage) => {
    try {
      const repeatedCopy = copiedMessageId.value === msg.id;
      const text = repeatedCopy ? fullChatMessageText(msg) : primaryChatMessageText(msg);
      const copied = await copyTextWithFallback(text, {
        promptLabel: 'Copy the message text manually:',
      });
      if (!copied) return;
      copiedMessageId.value = msg.id;
      copiedAllMessageId.value = repeatedCopy ? msg.id : null;

      if (copyStateResetTimer !== null) window.clearTimeout(copyStateResetTimer);
      copyStateResetTimer = window.setTimeout(() => {
        if (copiedMessageId.value === msg.id) {
          copiedMessageId.value = null;
          copiedAllMessageId.value = null;
        }
        copyStateResetTimer = null;
      }, 1200);
    } catch (error) {
      console.warn(error);
    }
  };

  const updateBranchMessage = (messageId: number, patch: Partial<ChatBranchMessage>) => {
    const idx = params.branch.value.findIndex((item) => item.id === messageId);
    if (idx === -1) return;
    params.branch.value[idx] = { ...params.branch.value[idx], ...patch };
  };

  const clearWorking = () => {
    workingLoadVersion += 1;
    openWorking.value = null;
  };

  const closeWorking = () => {
    const current = openWorking.value;
    if (!current) return;
    workingLoadVersion += 1;
    openWorking.value = { ...current, open: false, loading: false, error: '' };
  };

  // Reloads may replace every object without changing the visible path's identity.
  const currentBranchGuard = () => {
    const chatId = params.chatId.value;
    const leafId = params.branch.value.at(-1)?.id ?? null;
    const originalIds = new Set(params.branch.value.map((message) => message.id));
    return (resultBranch?: ChatBranchMessage[]) => {
      if (params.chatId.value !== chatId) return false;
      const currentLeafId = params.branch.value.at(-1)?.id ?? null;
      if (currentLeafId === leafId) return true;
      // A server refresh can expose this mutation's new path before its response.
      // Shared ancestors do not prove ownership after navigation to another branch.
      return currentLeafId !== null && !originalIds.has(currentLeafId) &&
        Boolean(resultBranch?.some((message) => message.id === currentLeafId));
    };
  };

  const replaceBranch = (nextBranch: ChatBranchMessage[] | null | undefined) => {
    clearWorking();
    params.branch.value = nextBranch || [];
  };

  const isBookmarkingMessage = (messageId: number | null | undefined) => {
    if (!messageId) return false;
    return bookmarkingMessageIds.value.has(messageId);
  };

  const toggleBookmark = async (msg: ChatBranchMessage) => {
    if (params.readOnly.value) return;
    const messageId = msg.id;
    if (!messageId) return;
    if (isBookmarkingMessage(messageId)) return;

    const nextPending = new Set(bookmarkingMessageIds.value);
    nextPending.add(messageId);
    bookmarkingMessageIds.value = nextPending;

    try {
      const payload = await api.post<{ message_id: number; bookmarked: boolean }>(
        `/api/bff/chat-messages/${messageId}/bookmark`,
        {}
      );
      updateBranchMessage(messageId, { bookmarked: Boolean(payload.bookmarked) });
    } catch (error) {
      console.error(error);
      alert(errorMessage(error, 'Failed to toggle bookmark.'));
    } finally {
      const next = new Set(bookmarkingMessageIds.value);
      next.delete(messageId);
      bookmarkingMessageIds.value = next;
    }
  };

  const branchMessageById = (messageId: number | null | undefined) => {
    if (!messageId) return null;
    return params.branch.value.find((item) => item.id === messageId) || null;
  };

  const hasSiblingBranches = (msg: ChatBranchMessage) => {
    if ((msg.siblings || []).length > 1) return true;
    return Boolean(msg.prev_sibling_id || msg.next_sibling_id);
  };

  const currentRetryConfigurationId = () => {
    const configId = params.selectedConfig.value || params.chat.value?.llm_configuration_id || null;
    return typeof configId === 'number' && Number.isFinite(configId) && configId > 0 ? configId : null;
  };

  const resetBranchOptions = () => {
    branchConfigId.value = currentRetryConfigurationId() ?? '';
    branchStartGeneration.value = true;
  };

  const branchRequestOptions = () => ({
    start_generation: branchStartGeneration.value,
    ...(typeof branchConfigId.value === 'number' && branchConfigId.value > 0
      ? { llm_configuration_id: branchConfigId.value }
      : {}),
  });

  const applyInChatBranch = async (payload: InChatBranchPayload) => {
    replaceBranch(payload.branch);
    const isCurrentBranch = currentBranchGuard();
    if (payload.chat) {
      await params.applyServerConfiguration?.(payload.chat.llm_configuration_id ?? null);
    }

    if (!isCurrentBranch()) return;
    const messageId = payload.generation?.message_id;
    if (messageId) {
      await params.startPolling(messageId);
    } else {
      await params.scrollToLastMessage();
    }
  };

  const retryConfigurationWarning = (message: ChatBranchMessage | null | undefined) => {
    if (!message || message.role !== 'assistant') return '';

    const messageConfigId =
      typeof message.llm_configuration_id === 'number' &&
      Number.isFinite(message.llm_configuration_id) &&
      message.llm_configuration_id > 0
        ? message.llm_configuration_id
        : null;
    const currentConfigId = currentRetryConfigurationId();

    if (!messageConfigId || !currentConfigId || messageConfigId === currentConfigId) return '';

    const originalLabel = params.messageConfigLabel(messageConfigId, message.llm_configuration_label_snapshot);
    const selectedLabel = params.messageConfigLabel(currentConfigId);

    return `Warning: this retry will use the original message configuration (${originalLabel}), not the currently selected chat configuration (${selectedLabel}).`;
  };

  const canDeleteMessage = (msg: ChatBranchMessage, _idx: number) => {
    if (historyReadOnly.value) return false;
    if (!msg.id) return false;
    if (msg.status === 'generating') return false;
    if (deletingMessageId.value === msg.id) return false;
    return true;
  };

  const deleteMessageTitle = (msg: ChatBranchMessage, _idx: number) => {
    if (params.readOnly.value) return 'Shared chats are read-only';
    if (historyReadOnly.value) return translate('Linked fork history is read-only. Send a follow-up instead.');
    if (!msg.id) return 'Message is not saved yet';
    if (msg.status === 'generating') return translate('Stop generation before deleting this history.');
    if (deletingMessageId.value === msg.id) return 'Deleting…';
    return 'Delete';
  };

  const confirmAndDeleteMessage = async (msg: ChatBranchMessage, idx: number) => {
    if (!msg.id) return;
    if (!canDeleteMessage(msg, idx)) {
      alert(deleteMessageTitle(msg, idx));
      return;
    }

    if (!confirm('Delete this message?')) return;

    deletingMessageId.value = msg.id;
    try {
      const payload = await api.post<{ branch: ChatBranchMessage[] }>(
        `/api/bff/chat-messages/${msg.id}/delete`,
        {}
      );
      replaceBranch(payload.branch);
    } catch (error) {
      console.error(error);
      alert(translate(errorMessage(error, 'Failed to delete the message.')));
    } finally {
      if (deletingMessageId.value === msg.id) deletingMessageId.value = null;
    }
  };

  const isWorkingOpen = (id: number | null | undefined) => {
    if (!id) return false;
    return openWorking.value?.messageId === id && openWorking.value.open;
  };

  const workingStateFor = (id: number | null | undefined) => {
    if (!id) return null;
    return openWorking.value?.messageId === id ? openWorking.value : null;
  };

  const loadWorking = async (messageId: number, stepId: number | 'latest' = 'latest') => {
    const current = openWorking.value;
    if (!current || current.messageId !== messageId) return;

    const loadVersion = workingLoadVersion + 1;
    workingLoadVersion = loadVersion;
    openWorking.value = { ...current, loading: true, error: '', revision: undefined };

    const paramsQuery = new URLSearchParams();
    if (stepId !== 'latest') paramsQuery.set('step_id', String(stepId));
    const suffix = paramsQuery.toString() ? `?${paramsQuery.toString()}` : '';

    try {
      const payload = await api.get<WorkingPayload>(
        `/api/bff/chat-messages/${messageId}/working${suffix}`,
        {
          showErrorBanner: false,
        }
      );
      if (workingLoadVersion !== loadVersion || openWorking.value?.messageId !== messageId) return;
      const selectedStepId = payload.selected_step_id ?? payload.step?.id ?? null;
      openWorking.value = {
        messageId,
        steps: payload.steps || [],
        selectedStepId,
        selectedStep: payload.step || null,
        revision: payload.revision,
        open: true,
        loading: false,
        error: '',
      };
    } catch (error) {
      if (workingLoadVersion !== loadVersion || openWorking.value?.messageId !== messageId) return;
      openWorking.value = {
        ...openWorking.value,
        loading: false,
        error: errorMessage(error, 'Failed to load working details.'),
      };
    }
  };

  const toggleWorking = (id: number | null | undefined) => {
    if (!id) return;
    const current = openWorking.value;
    if (current?.messageId === id && current.open) {
      closeWorking();
      return;
    }
    if (current?.messageId === id && current.loading) {
      clearWorking();
      return;
    }

    openWorking.value = {
      ...(current?.messageId === id ? current : {}),
      messageId: id,
      steps: current?.messageId === id ? current.steps : [],
      selectedStepId: current?.messageId === id ? current.selectedStepId : null,
      selectedStep: current?.messageId === id ? current.selectedStep : null,
      revision: undefined,
      open: false,
      loading: true,
      error: '',
    };
    void loadWorking(id, 'latest');
  };

  const selectWorkingStep = (
    messageId: number | null | undefined,
    stepId: number | null | undefined
  ) => {
    if (!messageId || !stepId) return;
    if (openWorking.value?.messageId !== messageId) return;
    void loadWorking(messageId, stepId);
  };

  const getOpenWorkingPollRequest = (messageId: number) => {
    const state = openWorking.value;
    if (!state || state.messageId !== messageId) return null;
    if (!state.open || state.loading || state.error) return null;
    return state.selectedStepId && state.selectedStepId > 0
      ? String(state.selectedStepId)
      : 'latest';
  };

  // Independent loads invalidate the inspector's position in the body cursor stream.
  // Poll projections keep this generation stable, so synchronization is one-shot.
  const getOpenWorkingPollSync = (messageId: number) =>
    getOpenWorkingPollRequest(messageId) ? String(workingLoadVersion) : undefined;

  const getOpenWorkingPollRevision = (messageId: number) => {
    const state = openWorking.value;
    return state?.messageId === messageId && state.open && !state.loading
      ? state.revision
      : undefined;
  };

  const applyWorkingPoll = (messageId: number, payload: PollResponse['working_open']) => {
    if (payload === undefined) return;
    if (payload === null) {
      if (openWorking.value?.messageId === messageId) clearWorking();
      return;
    }
    if (openWorking.value?.messageId !== messageId) return;
    if (!openWorking.value.open) return;
    if (openWorking.value.loading) return;

    const current = openWorking.value;
    if (payload.runtime_delta || payload.runtime_summary) {
      const delta = payload.runtime_delta;
      const step = current.selectedStep;
      if (!step || step.id !== (delta?.step_id ?? payload.runtime_summary?.id)) return;
      const items = (step.items || []).map((item) => !delta || item.id !== delta.item_id ? item : {
        ...item, contents: (item.contents || []).map((content) => content.id !== delta.content_id ? content : {
          ...content, content_text: (content.content_text || '') + delta.text,
        }),
      });
      openWorking.value = { ...current, selectedStep: { ...step, ...payload.runtime_summary, items } };
      return;
    }
    const selectedStepId =
      payload.selected_step_id !== undefined
        ? payload.selected_step_id
        : (payload.step?.id ?? current.selectedStepId);
    const steps = Array.isArray(payload.steps) ? payload.steps : current.steps;
    // Keep the reader on the selected step; new steps only extend the list.
    if (
      current.selectedStepId &&
      selectedStepId &&
      selectedStepId !== current.selectedStepId
    ) {
      openWorking.value = {
        ...current,
        steps,
        loading: false,
        error: '',
      };
      return;
    }

    const selectedStep =
      payload.step !== undefined
        ? payload.step
        : selectedStepId === current.selectedStepId
          ? current.selectedStep
          : null;
    openWorking.value = {
      ...current,
      steps,
      selectedStepId,
      selectedStep,
      revision:
        selectedStepId === null || selectedStep?.id === selectedStepId
          ? payload.revision
          : undefined,
      loading: false,
      error: '',
    };
  };

  const retryLastStep = async (msg: ChatBranchMessage) => {
    if (historyReadOnly.value) return;
    const messageId = msg.id;
    if (!params.chatId.value || !messageId) return;
    if (retryingMessageId.value === messageId) return;

    const retryWarning = retryConfigurationWarning(msg);
    if (retryWarning && !confirm(`${retryWarning}\n\nRetry anyway?`)) return;

    retryingMessageId.value = messageId;
    const isCurrentBranch = currentBranchGuard();

    try {
      const payload = await api.post<{ branch: ChatBranchMessage[]; generation: { message_id: number } }>(
        `/api/bff/chat-messages/${messageId}/retry-last-step`,
        {}
      );

      if (!isCurrentBranch(payload.branch)) return;
      replaceBranch(payload.branch);

      const generationId = payload.generation?.message_id;
      if (generationId) {
        await params.startPolling(generationId);
      }

      void params.scrollToLastMessage({ behavior: 'smooth', block: 'end' });
    } catch (error) {
      console.error(error);
      alert(errorMessage(error, 'Failed to retry the last step.'));
    } finally {
      if (retryingMessageId.value === messageId) retryingMessageId.value = null;
    }
  };

  const switchBranchHandler = async (
    messageId: number,
    direction?: 'prev' | 'next',
    targetId?: number
  ) => {
    if (historyReadOnly.value) return;
    if (!params.chatId.value) return;
    try {
      const payload = await api.post<{ branch: ChatBranchMessage[] }>(
        `/api/bff/chat-branches/${params.chatId.value}/switch`,
        {
          message_id: messageId,
          direction,
          target_id: targetId,
        }
      );
      replaceBranch(payload.branch);
      params.afterBranchSwitched?.();
    } catch (error) {
      console.error(error);
    }
  };

  const activateBranchHandler = async (messageId: number) => {
    if (historyReadOnly.value) return false;
    if (!params.chatId.value || !messageId) return false;

    try {
      const payload = await api.post<{ branch: ChatBranchMessage[] }>(
        `/api/bff/chat-branches/${params.chatId.value}/activate`,
        {
          message_id: messageId,
        }
      );
      replaceBranch(payload.branch);
      params.afterBranchSwitched?.();
      return true;
    } catch (error) {
      console.error(error);
      alert(errorMessage(error, 'Failed to activate the branch.'));
      return false;
    }
  };

  const extractEditableTextContents = (msg: ChatBranchMessage) => {
    const targets: Array<{ id: number; sequence: number; text: string }> = [];

    for (const part of sortedChatMessageContentParts(msg)) {
      if (msg.role === 'assistant' && (isSteeringContentPart(part) || isHandoffContextItemType(part.item_type))) continue;
      if (typeof part.content_id !== 'number') continue;
      targets.push({
        id: part.content_id,
        sequence: part.sequence ?? 0,
        text: String(part.text ?? ''),
      });
    }

    return targets;
  };

  const extractEditableMediaContents = (msg: ChatBranchMessage) => {
    if (!msg.id) return [];
    const attachments: ExistingChatAttachment[] = [];

    for (const content of msg.content?.media || []) {
      if (msg.role === 'assistant' && isHandoffContextItemType(content.item_type)) continue;
      const attachment = mapContentToExistingAttachment(content, msg.id);
      if (attachment) attachments.push(attachment);
    }

    return attachments;
  };

  const startEdit = (msg: ChatBranchMessage) => {
    if (historyReadOnly.value) return;
    if (!msg.id) return;
    void params.clearPendingFilesCollection(editPendingFiles);
    const targets = extractEditableTextContents(msg);
    const attachments = extractEditableMediaContents(msg);

    if (targets.length === 0 && attachments.length === 0) {
      alert('No editable text content found for this message.');
      return;
    }

    editingMessage.value = msg;
    modalMode.value = 'edit';
    editContentIds.value = targets.map((target) => target.id);
    editContents.value = targets.map((target) => target.text);
    editExistingAttachments.value = attachments;
    editRemovedAttachmentIds.value = [];
    editPendingFiles.value = [];
    editError.value = '';
  };

  const branchFromAssistant = async (msg: ChatBranchMessage) => {
    if (historyReadOnly.value) return;
    if (!msg.id || !params.chatId.value) return;
    if (branchingAssistantId.value === msg.id) return;
    branchingAssistantId.value = msg.id;
    const isCurrentBranch = currentBranchGuard();

    const configReady = await params.waitForConfigSync();
    if (!configReady) {
      branchingAssistantId.value = null;
      alert('Configuration change is still syncing. Please wait before starting a new generation.');
      return;
    }

    try {
      if (!isCurrentBranch()) return;
      const payload = await api.post<{ branch: ChatBranchMessage[]; generation: { message_id: number } }>(
        `/api/bff/chat-generation/${params.chatId.value}/generate`,
        { parent_id: msg.parent_id ?? null }
      );
      if (!isCurrentBranch(payload.branch)) return;
      replaceBranch(payload.branch);
      const messageId = payload.generation?.message_id;
      if (messageId) {
        await params.startPolling(messageId);
      }
    } catch (error) {
      console.error(error);
      alert('Failed to branch from assistant message.');
    } finally {
      branchingAssistantId.value = null;
    }
  };

  const openBranchModal = (msg: ChatBranchMessage, mode: Extract<EditModalMode, 'branch' | 'branch_new_chat'>) => {
    if (historyReadOnly.value) return;
    if (!msg.id) return;
    void params.clearPendingFilesCollection(editPendingFiles);
    const attachments = extractEditableMediaContents(msg);
    editingMessage.value = msg;
    modalMode.value = mode;
    editContentIds.value = [];
    editContents.value = [primaryChatMessageText(msg)];
    editExistingAttachments.value = attachments;
    editRemovedAttachmentIds.value = [];
    editPendingFiles.value = [];
    editError.value = '';
    resetBranchOptions();
  };

  const startBranch = (msg: ChatBranchMessage) => {
    if (historyReadOnly.value) return;
    if (!msg.id) return;
    if (msg.role === 'user') {
      openBranchModal(msg, 'branch');
      return;
    }

    void branchFromAssistant(msg);
  };

  const branchAssistantToNewChat = async (msg: ChatBranchMessage) => {
    if (historyReadOnly.value) return;
    if (!msg.id || !params.chatId.value) return;
    if (branchingNewChatMessageId.value != null) return;
    branchingNewChatMessageId.value = msg.id;

    const configReady = await params.waitForConfigSync();
    if (!configReady) {
      branchingNewChatMessageId.value = null;
      alert('Configuration change is still syncing. Please wait before starting a new generation.');
      return;
    }

    try {
      const payload = await api.post<{ chat: Chat; generation: { message_id: number } }>(
        `/api/bff/chat-generation/${params.chatId.value}/branch-to-new-chat`,
        { message_id: msg.id }
      );
      const nextChatId = payload.chat?.id;
      if (!nextChatId) throw new Error('Missing chat id');
      publishChatChange({ operation: 'touch', id: nextChatId, meta: { reason: 'branch-new-chat' } });
      await params.pushChatRoute(nextChatId);
    } catch (error) {
      console.error(error);
      alert(errorMessage(error, 'Failed to branch to new chat.'));
    } finally {
      if (branchingNewChatMessageId.value === msg.id) branchingNewChatMessageId.value = null;
    }
  };

  const startBranchToNewChat = (msg: ChatBranchMessage) => {
    if (historyReadOnly.value) return;
    if (!msg.id) return;
    if (msg.role === 'user') {
      openBranchModal(msg, 'branch_new_chat');
      return;
    }

    void branchAssistantToNewChat(msg);
  };

  const moveBranchToNewChat = async (msg: ChatBranchMessage) => {
    if (historyReadOnly.value) return;
    if (!msg.id || !params.chatId.value) return;
    if (!hasSiblingBranches(msg)) return;
    if (movingBranchToNewChatMessageId.value != null) return;

    movingBranchToNewChatMessageId.value = msg.id;

    try {
      const payload = await api.post<{
        chat: Chat;
        branch: ChatBranchMessage[];
        source_branch: ChatBranchMessage[];
      }>(`/api/bff/chat-branches/${params.chatId.value}/move-to-new-chat`, {
        message_id: msg.id,
      });

      replaceBranch(payload.source_branch);
      const nextChatId = payload.chat?.id;
      if (!nextChatId) throw new Error('Missing chat id');
      publishChatChange({ operation: 'touch', id: params.chatId.value, meta: { reason: 'branch-moved' } });
      publishChatChange({ operation: 'touch', id: nextChatId, meta: { reason: 'branch-move-new-chat' } });
      await params.pushChatRoute(nextChatId);
    } catch (error) {
      console.error(error);
      alert(errorMessage(error, 'Failed to move branch to new chat.'));
    } finally {
      if (movingBranchToNewChatMessageId.value === msg.id) movingBranchToNewChatMessageId.value = null;
    }
  };

  const resetEditState = () => {
    editingMessage.value = null;
    editContentIds.value = [];
    editContents.value = [];
    editExistingAttachments.value = [];
    editRemovedAttachmentIds.value = [];
    editPendingFiles.value = [];
    editError.value = '';
  };

  const cancelEdit = () => {
    void params.clearPendingFilesCollection(editPendingFiles);
    resetEditState();
  };

  const removeEditExistingAttachment = (contentId: number) => {
    editRemovedAttachmentIds.value = [...new Set([...editRemovedAttachmentIds.value, contentId])];
    editExistingAttachments.value = editExistingAttachments.value.filter((item) => item.id !== contentId);
  };

  const addEditPendingFiles = (files: File[]) => {
    if (historyReadOnly.value) return;
    if (!files.length) return;
    const setError = (error: string) => {
      editError.value = error;
    };
    if (params.addPendingFilesToCollection) {
      params.addPendingFilesToCollection(editPendingFiles, files, editUploadPolicy.value, setError);
      return;
    }

    const { accepted, errors } = validateFilesForChatUpload(files, editUploadPolicy.value);
    if (accepted.length > 0) editPendingFiles.value = [...editPendingFiles.value, ...createPendingChatFiles(accepted)];
    setError(errors[0] || '');
  };

  const removeEditPendingFile = (id: string) => {
    void params.removePendingFileFromCollection(editPendingFiles, id);
  };

  const setEditPendingFileOriginal = (id: string, keepOriginal: boolean) => {
    if (savingEdit.value) return;
    params.setPendingFileOriginalInCollection?.(editPendingFiles, id, keepOriginal);
  };

  const saveEdit = async () => {
    if (historyReadOnly.value) return;
    if (!editingMessage.value?.id || savingEdit.value) return;
    if (editAttachmentPolicyError.value) return;
    const savingMessageId = editingMessage.value.id;
    const isCurrentBranch = currentBranchGuard();
    savingEdit.value = true;
    editError.value = '';

    try {
      if (modalMode.value === 'edit') {
        const updates = editContentIds.value.map((id, idx) => ({
          id,
          content_text: editContents.value[idx] ?? '',
        }));

        const hasTextUpdates = updates.length > 0;
        const uploadIds =
          editPendingFiles.value.length > 0 ? await params.ensurePendingFilesUploaded(editPendingFiles) : [];

        const updatePayload = buildMessageUpdatePayload(
          hasTextUpdates ? updates : null,
          editRemovedAttachmentIds.value,
          uploadIds
        );

        const payload = await api.patch<{ branch: ChatBranchMessage[] }>(
          `/api/bff/chat-messages/${editingMessage.value.id}`,
          updatePayload
        );
        replaceBranch(payload.branch);
        resetEditState();
      } else {
        const branchMode = modalMode.value;
        const editingMessageId = savingMessageId;

        const configReady = await params.waitForConfigSync();
        if (!configReady) {
          alert(CONFIG_SYNC_PENDING_MESSAGE);
          return;
        }

        const uploadIds =
          editPendingFiles.value.length > 0
            ? await params.ensurePendingFilesUploaded(editPendingFiles, undefined, {
                llmConfigurationId: branchConfigOverride.value,
              })
            : [];
        const hasBranchFiles = editExistingAttachments.value.length > 0 || uploadIds.length > 0;
        const content = editContents.value[0] ?? '';

        const branchPayload = {
          message_id: editingMessageId,
          ...(hasBranchFiles
            ? buildSendPayload(content, uploadIds, editExistingAttachments.value)
            : { content }),
          ...branchRequestOptions(),
        };

        if (branchMode === 'branch_new_chat') {
          branchingNewChatMessageId.value = editingMessageId;
          const payload = await api.post<NewChatBranchPayload>(
            `/api/bff/chat-generation/${params.chatId.value}/branch-to-new-chat`,
            branchPayload
          );
          const nextChatId = payload.chat?.id;
          if (!nextChatId) throw new Error('Missing chat id');
          resetEditState();
          publishChatChange({ operation: 'touch', id: nextChatId, meta: { reason: 'branch-new-chat' } });
          await params.pushChatRoute(nextChatId);
          return;
        }

        if (!isCurrentBranch()) return;
        const payload = await api.post<InChatBranchPayload>(
          `/api/bff/chat-generation/${params.chatId.value}/branch`,
          branchPayload
        );
        if (!isCurrentBranch(payload.branch)) return;
        resetEditState();
        await applyInChatBranch(payload);
      }
    } catch (error) {
      console.error(error);
      editError.value =
        modalMode.value === 'edit'
          ? errorMessage(error, 'Failed to save the message.')
          : modalMode.value === 'branch_new_chat'
            ? errorMessage(error, 'Failed to branch to new chat.')
            : errorMessage(error, 'Failed to branch.');
      alert(editError.value);
    } finally {
      if (branchingNewChatMessageId.value === savingMessageId) branchingNewChatMessageId.value = null;
      savingEdit.value = false;
    }
  };

  watch(
    () => params.branch.value.map((message) => message.id).join(':'),
    () => {
      const messageId = openWorking.value?.messageId;
      if (!messageId) return;
      if (!params.branch.value.some((message) => message.id === messageId)) clearWorking();
    }
  );

  watch(() => params.chatId.value, clearWorking, { flush: 'sync' });
  watch(
    () => params.branch.value,
    () => {
      const current = openWorking.value;
      if (!current) return;
      workingLoadVersion += 1;
      openWorking.value = { ...current, revision: undefined, loading: false };
      if (current.open && params.branch.value.some((message) => message.id === current.messageId)) {
        void loadWorking(current.messageId, current.selectedStepId || 'latest');
      }
    },
    { flush: 'sync' }
  );

  const dispose = async () => {
    clearWorking();
    if (copyStateResetTimer !== null) {
      window.clearTimeout(copyStateResetTimer);
      copyStateResetTimer = null;
    }
    await params.clearPendingFilesCollection(editPendingFiles);
  };

  return {
    copiedMessageId,
    copiedAllMessageId,
    retryingMessageId,
    branchingAssistantId,
    branchingNewChatMessageId,
    movingBranchToNewChatMessageId,
    isBookmarkingMessage,
    editingMessage,
    modalMode,
    branchConfigId,
    branchStartGeneration,
    editAttachmentsEnabled,
    editAttachmentAccept,
    editAttachmentHelp,
    editAttachmentPolicyError,
    editErrorText,
    editContents,
    editExistingAttachments,
    editPendingFiles,
    editError,
    savingEdit,
    editSaveLabel,
    messagePrimaryText,
    copyMessage,
    toggleBookmark,
    branchMessageById,
    replaceBranch,
    retryConfigurationWarning,
    canDeleteMessage,
    deleteMessageTitle,
    confirmAndDeleteMessage,
    isWorkingOpen,
    workingStateFor,
    toggleWorking,
    selectWorkingStep,
    getOpenWorkingPollRequest,
    getOpenWorkingPollRevision,
    getOpenWorkingPollSync,
    applyWorkingPoll,
    retryLastStep,
    switchBranchHandler,
    activateBranchHandler,
    startEdit,
    startBranch,
    startBranchToNewChat,
    moveBranchToNewChat,
    cancelEdit,
    removeEditExistingAttachment,
    addEditPendingFiles,
    removeEditPendingFile,
    setEditPendingFileOriginal,
    saveEdit,
    dispose,
  };
}
