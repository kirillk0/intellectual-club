import { computed, ref } from 'vue';

const apiMocks = vi.hoisted(() => ({
  del: vi.fn(),
  patch: vi.fn(),
  post: vi.fn(),
  isHttpError: vi.fn(),
}));

vi.mock('@/api/client', () => ({
  api: apiMocks,
  getApiErrorMessage: (_error: unknown, fallback: string) => fallback,
  isHttpError: apiMocks.isHttpError,
}));

import {
  queuedMessageAttachments,
  queuedMessageText,
  useChatQueueRuntime,
} from '@/features/chat/model/useChatQueueRuntime';
import type { ChatQueuedMessage } from '@/features/chat/model/chatViewModel.shared';

const followUp = (status: 'pending' | 'blocked' = 'pending'): ChatQueuedMessage => ({
  id: 10,
  chat_id: 2,
  kind: 'follow_up',
  status,
  anchor_message_id: 8,
  blocked_reason: status === 'blocked' ? 'generation_error' : null,
  contents: [
    { id: 101, sequence: 1, kind: 'text', content_text: 'First\nfollow-up' },
    {
      id: 102,
      sequence: 2,
      kind: 'media',
      file: {
        id: 501,
        external_id: 'file-501',
        filename: 'notes.txt',
        mime_type: 'text/plain',
        size_bytes: 12,
      },
    },
  ],
});

const failedSteer = (): ChatQueuedMessage => ({
  id: 20,
  chat_id: 2,
  kind: 'steer',
  status: 'blocked',
  target_generation_message_id: 8,
  blocked_reason: 'steering_failed',
  attempt_count: 1,
  contents: [{ id: 201, sequence: 1, kind: 'text', content_text: 'Failed instruction' }],
});

const createRuntime = (
  messages = [followUp()],
  readOnly = false,
  waitForConfigSync?: () => Promise<boolean>
) => {
  const queuedMessages = ref<ChatQueuedMessage[]>(messages);
  const composerDraft = ref('');
  const loadError = ref('');
  const chatId = ref(2);
  const activeGenerationId = ref<number | null>(8);
  const cancelingGenerationId = ref<number | null>(null);
  const refreshChat = vi.fn().mockResolvedValue(undefined);
  const refreshDraftAttachments = vi.fn().mockResolvedValue(undefined);
  const ensurePendingFilesUploaded = vi.fn().mockResolvedValue(['upload-1']);
  const clearPendingFilesCollection = vi.fn(async (files: { value: unknown[] }) => {
    files.value = [];
  });

  const runtime = useChatQueueRuntime({
    chatId: computed(() => chatId.value),
    activeGenerationId,
    cancelingGenerationId,
    queuedMessages,
    composerDraft,
    refreshDraftAttachments,
    readOnly: computed(() => readOnly),
    loadError,
    fileUploadPolicy: computed(() => ({
      allowsFiles: true,
      imagesOnly: false,
      maxFileSizeBytes: 1024,
      accept: '',
    })),
    ensurePendingFilesUploaded,
    removePendingFileFromCollection: vi.fn(async () => undefined),
    clearPendingFilesCollection,
    refreshChat,
    waitForConfigSync,
  });

  return { runtime, queuedMessages, composerDraft, loadError, refreshChat, refreshDraftAttachments, chatId, activeGenerationId, cancelingGenerationId };
};

describe('chat queue runtime', () => {
  beforeEach(() => {
    apiMocks.del.mockReset();
    apiMocks.patch.mockReset();
    apiMocks.post.mockReset();
    apiMocks.isHttpError.mockReset().mockReturnValue(false);
    vi.restoreAllMocks();
  });

  it('normalizes conventional queued text and attachment payloads', () => {
    expect(queuedMessageText(followUp())).toBe('First\nfollow-up');
    expect(queuedMessageAttachments(followUp())).toEqual([
      expect.objectContaining({
        id: 102,
        queuedMessageId: 10,
        name: 'notes.txt',
        mimeType: 'text/plain',
        size: 12,
      }),
    ]);
  });

  it('edits text and removes attachments without changing queue identity', async () => {
    const updated = {
      ...followUp(),
      contents: [{ id: 101, sequence: 1, kind: 'text', content_text: 'Updated' }],
    } satisfies ChatQueuedMessage;
    apiMocks.patch.mockResolvedValueOnce({ queued_message: updated });
    const { runtime, queuedMessages } = createRuntime();

    runtime.startEdit(followUp());
    runtime.editContents.value = ['Updated'];
    runtime.removeEditExistingAttachment(102);
    await runtime.saveEdit();

    expect(apiMocks.patch).toHaveBeenCalledWith('/api/bff/chat-queued-messages/10', {
      content: 'Updated',
      remove_content_ids: [102],
    });
    expect(queuedMessages.value).toEqual([updated]);
    expect(runtime.editingQueuedMessage.value).toBeNull();
  });

  it('edits steering into an attachment-only instruction', async () => {
    const message = failedSteer();
    apiMocks.patch.mockResolvedValueOnce({ queued_message: message });
    const { runtime } = createRuntime([message]);
    runtime.startEdit(message);
    runtime.editContents.value = [''];
    runtime.addEditPendingFiles([new File(['notes'], 'notes.txt', { type: 'text/plain' })]);
    expect(runtime.editPendingFiles.value).toHaveLength(1);
    await runtime.saveEdit();
    expect(apiMocks.patch).toHaveBeenCalledWith('/api/bff/chat-queued-messages/20', {
      content: '', upload_ids: ['upload-1'],
    });
    expect(runtime.editingQueuedMessage.value).toBeNull();
  });

  it('restores text and reloads the transferred attachments after queue removal', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    apiMocks.del.mockResolvedValueOnce({
      queued_message: {
        ...followUp(),
        status: 'canceled',
        contents: [],
      },
    });
    const { runtime, queuedMessages, composerDraft, refreshDraftAttachments } = createRuntime();

    await runtime.removeFromQueue(followUp());

    expect(apiMocks.del).toHaveBeenCalledWith('/api/bff/chat-queued-messages/10?restore_attachments=true');
    expect(refreshDraftAttachments).toHaveBeenCalledOnce();
    expect(queuedMessages.value).toEqual([]);
    expect(composerDraft.value).toBe('First\nfollow-up');
  });

  it.each(['Existing draft', ' \n'])('preserves nonempty composer text %j when removing a queued item', async (text) => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    apiMocks.del.mockResolvedValueOnce({ queued_message: { ...followUp(), status: 'canceled' } });
    const { runtime, queuedMessages, composerDraft, refreshDraftAttachments } = createRuntime();
    composerDraft.value = text;

    await runtime.removeFromQueue(followUp());

    expect(queuedMessages.value).toEqual([]);
    expect(composerDraft.value).toBe(text);
    expect(refreshDraftAttachments).toHaveBeenCalledOnce();
  });

  it('preserves text entered while removing a queued item', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    let finishRemoval!: () => void;
    apiMocks.del.mockReturnValueOnce(new Promise((resolve) => {
      finishRemoval = () => resolve({ queued_message: { ...followUp(), status: 'canceled' } });
    }));
    const { runtime, composerDraft } = createRuntime();

    const removing = runtime.removeFromQueue(followUp());
    composerDraft.value = 'New draft';
    finishRemoval();
    await removing;

    expect(composerDraft.value).toBe('New draft');
  });

  it('does not restore removed text into another chat', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    let finishRemoval!: () => void;
    apiMocks.del.mockReturnValueOnce(new Promise((resolve) => {
      finishRemoval = () => resolve({ queued_message: { ...followUp(), status: 'canceled' } });
    }));
    const { runtime, composerDraft, chatId, refreshDraftAttachments } = createRuntime();

    const removing = runtime.removeFromQueue(followUp());
    chatId.value = 3;
    finishRemoval();
    await removing;

    expect(composerDraft.value).toBe('');
    expect(refreshDraftAttachments).not.toHaveBeenCalled();
  });

  it('leaves the composer empty when queue removal fails', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    apiMocks.del.mockRejectedValueOnce(new Error('refused'));
    const { runtime, queuedMessages, composerDraft, loadError, refreshDraftAttachments } = createRuntime();

    await runtime.removeFromQueue(followUp());

    expect(queuedMessages.value).toEqual([followUp()]);
    expect(composerDraft.value).toBe('');
    expect(loadError.value).toBe('Failed to remove queued message.');
    expect(refreshDraftAttachments).not.toHaveBeenCalled();
  });

  it('sends only the follow-up head and refreshes server generation state', async () => {
    apiMocks.post.mockResolvedValueOnce({
      queued_message: { ...followUp(), status: 'delivered' },
    });
    const { runtime, refreshChat } = createRuntime();

    await runtime.sendNext(followUp('blocked'));

    expect(apiMocks.post).toHaveBeenCalledWith('/api/bff/chat-queued-messages/10/send-next', {});
    expect(refreshChat).toHaveBeenCalledTimes(1);
  });

  it('sends the next follow-up only after a pending configuration change is confirmed', async () => {
    let confirmConfig: (ready: boolean) => void = () => {};
    const waitForConfigSync = vi.fn(
      () => new Promise<boolean>((resolve) => {
        confirmConfig = resolve;
      })
    );
    apiMocks.post.mockResolvedValueOnce({
      queued_message: { ...followUp(), status: 'delivered' },
    });
    const { runtime } = createRuntime([followUp()], false, waitForConfigSync);

    const sending = runtime.sendNext(followUp('blocked'));
    await Promise.resolve();
    expect(waitForConfigSync).toHaveBeenCalledTimes(1);
    expect(apiMocks.post).not.toHaveBeenCalled();

    confirmConfig(true);
    await sending;
    expect(apiMocks.post).toHaveBeenCalledWith('/api/bff/chat-queued-messages/10/send-next', {});
  });

  it('keeps the follow-up queued when the configuration change does not settle', async () => {
    const { runtime, loadError, refreshChat } = createRuntime(
      [followUp()],
      false,
      vi.fn().mockResolvedValue(false)
    );

    await runtime.sendNext(followUp('blocked'));

    expect(apiMocks.post).not.toHaveBeenCalled();
    expect(refreshChat).not.toHaveBeenCalled();
    expect(loadError.value).toBe('Configuration change is still syncing. Please wait.');
    expect(runtime.queueActionId.value).toBeNull();
  });

  it('keeps quarantined steering visible and editable without treating it as follow-up backlog', async () => {
    const failed = failedSteer();
    const edited = {
      ...failed,
      contents: [{ id: 201, sequence: 1, kind: 'text', content_text: 'Fixed instruction' }],
    } satisfies ChatQueuedMessage;
    apiMocks.patch.mockResolvedValueOnce({ queued_message: edited });
    const { runtime, queuedMessages } = createRuntime([failed]);

    expect(runtime.visibleQueuedMessages.value).toEqual([failed]);
    expect(runtime.hasFollowUpBacklog.value).toBe(false);
    expect(runtime.headFollowUpId.value).toBeNull();
    runtime.startEdit(failed);
    runtime.editContents.value = ['Fixed instruction'];
    await runtime.saveEdit();

    expect(queuedMessages.value).toEqual([edited]);
    expect(queuedMessages.value[0]?.status).toBe('blocked');
    expect(apiMocks.post).not.toHaveBeenCalled();
    expect(runtime.editingQueuedMessage.value).toBeNull();
  });

  it('retries quarantined steering independently of the follow-up head', async () => {
    const failed = failedSteer();
    const pending = { ...failed, status: 'pending', blocked_reason: null } satisfies ChatQueuedMessage;
    apiMocks.post.mockResolvedValueOnce({ queued_message: pending });
    const { runtime, queuedMessages, refreshChat } = createRuntime([followUp('blocked'), failed]);

    await runtime.sendNext(failed);

    expect(apiMocks.post).toHaveBeenCalledWith('/api/bff/chat-queued-messages/20/send-next', {});
    expect(queuedMessages.value).toEqual([followUp('blocked'), pending]);
    expect(refreshChat).toHaveBeenCalledTimes(1);
    expect(runtime.queueActionId.value).toBeNull();
  });

  it('uses the authoritative terminal retry response without unblocking a canceled follow-up', async () => {
    const failed = failedSteer();
    const converted = {
      ...failed,
      kind: 'follow_up',
      target_generation_message_id: null,
      anchor_message_id: 8,
      blocked_reason: 'generation_canceled',
    } satisfies ChatQueuedMessage;
    apiMocks.post.mockResolvedValueOnce({ queued_message: converted });
    const { runtime, queuedMessages } = createRuntime([failed]);

    await runtime.sendNext(failed);

    expect(queuedMessages.value).toEqual([converted]);
    expect(runtime.headFollowUpId.value).toBe(failed.id);
    expect(apiMocks.post).toHaveBeenCalledTimes(1);
  });

  it('removes a queue entry moved to another chat from the source panel', async () => {
    const failed = failedSteer();
    apiMocks.post.mockResolvedValueOnce({
      queued_message: { ...failed, kind: 'follow_up', chat_id: 3, status: 'pending', blocked_reason: null },
    });
    const { runtime, queuedMessages, refreshChat } = createRuntime([followUp(), failed]);

    await runtime.sendNext(failed);

    expect(queuedMessages.value).toEqual([followUp()]);
    expect(refreshChat).toHaveBeenCalledTimes(1);
  });

  it('keeps a rejected retry and any unsaved edit draft while refreshing the authoritative queue', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    const error = { status: 409, bodyJson: { code: 'queued_steering_changed' } };
    apiMocks.isHttpError.mockImplementation((value) => value === error);
    apiMocks.post.mockRejectedValueOnce(error);
    const failed = failedSteer();
    const { runtime, queuedMessages, loadError, refreshChat } = createRuntime([failed]);
    runtime.startEdit(failed);
    runtime.editContents.value = ['Unsaved correction'];

    await runtime.sendNext(failed);

    expect(queuedMessages.value).toEqual([failed]);
    expect(runtime.editContents.value).toEqual(['Unsaved correction']);
    expect(runtime.editingQueuedMessage.value?.id).toBe(failed.id);
    expect(loadError.value).toBe('This steering message changed. Refresh and try again.');
    expect(refreshChat).toHaveBeenCalledTimes(1);
    expect(runtime.queueActionId.value).toBeNull();
  });

  it('retains a refused quarantined edit draft without issuing a retry', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    apiMocks.patch.mockRejectedValueOnce(new Error('refused'));
    const failed = failedSteer();
    const { runtime, queuedMessages } = createRuntime([failed]);
    runtime.startEdit(failed);
    runtime.editContents.value = ['Correction'];

    await runtime.saveEdit();

    expect(runtime.editContents.value).toEqual(['Correction']);
    expect(runtime.editingQueuedMessage.value?.id).toBe(failed.id);
    expect(runtime.editError.value).toBe('Failed to update queued message.');
    expect(queuedMessages.value).toEqual([failed]);
    expect(apiMocks.post).not.toHaveBeenCalled();
  });

  it('does not retry pending steering, unrelated blocked entries, non-head follow-ups or read-only queues', async () => {
    const { runtime } = createRuntime([followUp(), failedSteer()]);
    await runtime.sendNext({ ...failedSteer(), status: 'pending', blocked_reason: null });
    await runtime.sendNext({ ...failedSteer(), blocked_reason: 'generation_error' });
    await runtime.sendNext({ ...followUp(), id: 30 });
    const readonly = createRuntime([failedSteer()], true);
    await readonly.runtime.sendNext(failedSteer());
    expect(apiMocks.post).not.toHaveBeenCalled();
  });

  it('requests immediate delivery once and keeps pending steering visible until committed', async () => {
    const pending = { ...failedSteer(), status: 'pending', blocked_reason: null } satisfies ChatQueuedMessage;
    const immediate = { ...pending, delivery_mode: 'immediate' } satisfies ChatQueuedMessage;
    let resolve!: (payload: { queued_message: ChatQueuedMessage }) => void;
    apiMocks.post.mockImplementationOnce(() => new Promise((done) => { resolve = done; }));
    const { runtime, queuedMessages, refreshChat } = createRuntime([pending]);

    const request = runtime.deliverNow(pending);
    expect(runtime.queueActionId.value).toBe(pending.id);
    await runtime.deliverNow(pending);
    expect(apiMocks.post).toHaveBeenCalledTimes(1);
    expect(apiMocks.post).toHaveBeenCalledWith('/api/bff/chat-queued-messages/20/deliver-now', {});
    expect(queuedMessages.value).toEqual([pending]);

    resolve({ queued_message: immediate });
    await request;
    expect(queuedMessages.value).toEqual([immediate]);
    expect(runtime.queueActionId.value).toBeNull();
    expect(refreshChat).toHaveBeenCalledTimes(1);
    await runtime.deliverNow(pending);
    expect(apiMocks.post).toHaveBeenCalledTimes(1);
  });

  it('does not resurrect steering already delivered by polling', async () => {
    const pending = { ...failedSteer(), status: 'pending', blocked_reason: null } satisfies ChatQueuedMessage;
    let resolve!: (payload: { queued_message: ChatQueuedMessage }) => void;
    apiMocks.post.mockImplementationOnce(() => new Promise((done) => { resolve = done; }));
    const { runtime, queuedMessages } = createRuntime([pending]);
    const request = runtime.deliverNow(pending);
    queuedMessages.value = [];
    resolve({ queued_message: { ...pending, delivery_mode: 'immediate' } });
    await request;
    expect(queuedMessages.value).toEqual([]);
  });

  it('accepts an already delivered response without sending the instruction again', async () => {
    const pending = { ...failedSteer(), status: 'pending', blocked_reason: null } satisfies ChatQueuedMessage;
    apiMocks.post.mockResolvedValueOnce({ queued_message: { ...pending, status: 'delivered' } });
    const { runtime, queuedMessages } = createRuntime([pending]);
    await runtime.deliverNow(pending);
    expect(queuedMessages.value).toEqual([]);
    expect(apiMocks.post).toHaveBeenCalledTimes(1);
  });

  it('refreshes stale steering on conflict and keeps the instruction on error', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    const pending = { ...failedSteer(), status: 'pending', blocked_reason: null } satisfies ChatQueuedMessage;
    const error = { status: 409, bodyJson: { code: 'generation_not_active' } };
    apiMocks.isHttpError.mockImplementation((value) => value === error);
    apiMocks.post.mockRejectedValueOnce(error);
    const { runtime, queuedMessages, loadError, refreshChat } = createRuntime([pending]);
    refreshChat.mockImplementation(async () => { loadError.value = ''; });
    await runtime.deliverNow(pending);
    expect(queuedMessages.value).toEqual([pending]);
    expect(loadError.value).toBe('Generation is no longer active.');
    expect(refreshChat).toHaveBeenCalledTimes(1);
    expect(runtime.queueActionId.value).toBeNull();
  });

  it('ignores a response after navigating to another chat', async () => {
    const pending = { ...failedSteer(), status: 'pending', blocked_reason: null } satisfies ChatQueuedMessage;
    let resolve!: (payload: { queued_message: ChatQueuedMessage }) => void;
    apiMocks.post.mockImplementationOnce(() => new Promise((done) => { resolve = done; }));
    const { runtime, queuedMessages, chatId, refreshChat } = createRuntime([pending]);
    const request = runtime.deliverNow(pending);
    chatId.value = 3;
    queuedMessages.value = [];
    resolve({ queued_message: { ...pending, delivery_mode: 'immediate' } });
    await request;
    expect(queuedMessages.value).toEqual([]);
    expect(refreshChat).not.toHaveBeenCalled();
  });

  it('unblocks the new chat without allowing a stale request to clear its action', async () => {
    const pending = { ...failedSteer(), status: 'pending', blocked_reason: null } satisfies ChatQueuedMessage;
    const next = { ...pending, id: 21, chat_id: 3 } satisfies ChatQueuedMessage;
    let resolveOld!: (payload: { queued_message: ChatQueuedMessage }) => void;
    let resolveNew!: (payload: { queued_message: ChatQueuedMessage }) => void;
    apiMocks.post.mockImplementationOnce(() => new Promise((done) => { resolveOld = done; }));
    apiMocks.post.mockImplementationOnce(() => new Promise((done) => { resolveNew = done; }));
    const { runtime, queuedMessages, chatId, refreshChat } = createRuntime([pending]);
    const oldRequest = runtime.deliverNow(pending);
    chatId.value = 3;
    queuedMessages.value = [next];
    expect(runtime.queueActionId.value).toBeNull();
    const newRequest = runtime.deliverNow(next);
    expect(runtime.queueActionId.value).toBe(next.id);

    resolveOld({ queued_message: { ...pending, delivery_mode: 'immediate' } });
    await oldRequest;
    expect(runtime.queueActionId.value).toBe(next.id);
    expect(queuedMessages.value).toEqual([next]);
    expect(refreshChat).not.toHaveBeenCalled();

    resolveNew({ queued_message: { ...next, delivery_mode: 'immediate' } });
    await newRequest;
    expect(runtime.queueActionId.value).toBeNull();
    expect(queuedMessages.value[0]?.delivery_mode).toBe('immediate');
  });

  it('rejects immediate delivery for inactive, read-only, canceling or non-pending steering', async () => {
    const pending = { ...failedSteer(), status: 'pending', blocked_reason: null } satisfies ChatQueuedMessage;
    const context = createRuntime([pending, followUp()]);
    await context.runtime.deliverNow(followUp());
    await context.runtime.deliverNow({ ...pending, id: 99 });
    context.activeGenerationId.value = null;
    await context.runtime.deliverNow(pending);
    context.activeGenerationId.value = 9;
    await context.runtime.deliverNow(pending);
    context.activeGenerationId.value = 8;
    context.cancelingGenerationId.value = 8;
    await context.runtime.deliverNow(pending);
    await createRuntime([pending], true).runtime.deliverNow(pending);
    await createRuntime([failedSteer()]).runtime.deliverNow(failedSteer());
    await createRuntime([{ ...pending, status: 'delivered' }]).runtime.deliverNow(pending);
    expect(apiMocks.post).not.toHaveBeenCalled();
  });

});
