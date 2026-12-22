import { flushPromises, mount, type VueWrapper } from '@vue/test-utils';
import { defineComponent, h, markRaw, ref, type Ref } from 'vue';
import { createMemoryHistory, createRouter } from 'vue-router';
import { VueQueryPlugin } from '@tanstack/vue-query';

const apiMocks = vi.hoisted(() => ({
  get: vi.fn(),
  post: vi.fn(),
  put: vi.fn(),
  patch: vi.fn(),
  del: vi.fn(),
}));

const exportMocks = vi.hoisted(() => ({
  build: vi.fn(),
  save: vi.fn(),
}));

vi.mock('@/api/client', () => ({
  api: apiMocks,
  getApiErrorMessage: (error: unknown, fallback: string) =>
    error instanceof Error && error.message ? error.message : fallback,
  isHttpError: (error: unknown) =>
    error instanceof Error && typeof (error as Error & { status?: unknown }).status === 'number',
}));

vi.mock('@/features/chat/chatHtmlExport', () => ({
  buildChatHtmlExport: exportMocks.build,
}));

vi.mock('@/utils/download', async (importOriginal) => {
  const original = await importOriginal<typeof import('@/utils/download')>();
  return {
    ...original,
    saveBlobAsFile: exportMocks.save,
  };
});

import type {
  ChatSettingsStatePayload,
  ChatStatePayload,
} from '@/features/chat/model/chatViewModel.shared';
import ChatMessageBubble from '@/components/chat/ChatMessageBubble.vue';
import { useChatReadStateRuntime } from '@/features/chat/model/useChatReadStateRuntime';
import type { ChatReadState } from '@/types/api';
import { useChatViewModel } from '@/features/chat/useChatViewModel';
import { useNavigationStack } from '@/features/stack/navigationStack';
import StackRouterView from '@/components/StackRouterView.vue';
import { useCrudEditor } from '@/features/catalogs/model/useCrudEditor';
import { serverStateKeys, serverStateQueryClient } from '@/features/serverState/queryClient';

type ChatViewModel = ReturnType<typeof useChatViewModel>;

const chatState = (
  id: number,
  llmConfigurationId: number | null = null
): ChatStatePayload => ({
  chat: {
    id,
    bot_id: null,
    llm_configuration_id: llmConfigurationId,
    can_edit: true,
    shared_incoming: false,
  } as ChatStatePayload['chat'],
  branch: [],
  relations: {
    parent: null,
    children_by_message_id: {},
    children_without_message: [],
  },
  active_generation_message_id: null,
  idle_revision: `revision-${id}`,
});

const chatSettings = (
  llmConfigurations: ChatSettingsStatePayload['options']['llm_configurations'] = []
): ChatSettingsStatePayload => ({
  chat_blocks: [],
  chat_tool_bindings: [],
  prompt_sources: {
    bot: [],
    chat: [],
    configuration: [],
    user: [],
  },
  prompt_blocks: [],
  compiled_prompt_text: '',
  counters: {
    prompt_token_count: 0,
    history_token_count: 0,
    history_message_count: 0,
  },
  active_tool_instances: [],
  active_tool_bindings: [],
  artifact_tools_available: false,
  binding_options: [],
  options: {
    bots: [],
    llm_configurations: llmConfigurations,
    knowledge_blocks: [],
    tool_instances: [],
  },
});

let activeWrapper: VueWrapper | null = null;
const originalScrollIntoView = HTMLElement.prototype.scrollIntoView;

async function mountViewModel(path = '/chats/1', previousPath?: string, renderMessages = false) {
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: '/chats', name: 'chats', component: { template: '<div />' } },
      { path: '/chats/:id', name: 'chat', component: { template: '<div />' } },
    ],
  });
  let previousRoute = null;
  if (previousPath) {
    await router.push(previousPath);
    previousRoute = router.currentRoute.value;
  }
  await router.push(path);
  await router.isReady();

  let viewModel!: ChatViewModel;
  const Harness = defineComponent({
    setup() {
      viewModel = useChatViewModel();
      return () => h('div', { onLoadCapture: viewModel.messageWindow.onImageLoad }, renderMessages
        ? [
            viewModel.messageWindow.start.value ? h('button', { ref: viewModel.messageWindow.setMarker }) : null,
            ...viewModel.messageWindow.messages.value.map(({ msg, idx }) => h(ChatMessageBubble, {
              key: msg.id, message: msg, index: idx,
              registerRef: (el) => viewModel.setMessageRef(msg.id, el),
            })),
            viewModel.messageWindow.remaining.value ? h('button', { ref: viewModel.messageWindow.setLaterMarker }) : null,
          ]
        : []);
    },
  });

  activeWrapper = mount(Harness, { attachTo: document.body, global: { plugins: [router] } });
  return { viewModel, router, previousRoute };
}

describe('useChatViewModel loading', () => {
  beforeEach(() => {
    serverStateQueryClient.clear();
    Object.values(apiMocks).forEach((mock) => mock.mockReset());
    apiMocks.post.mockResolvedValue(undefined);
    apiMocks.put.mockResolvedValue(undefined);
    apiMocks.patch.mockResolvedValue(undefined);
    apiMocks.del.mockResolvedValue(undefined);
    exportMocks.build.mockReset();
    exportMocks.save.mockReset();
    vi.stubGlobal('matchMedia', () => ({
      matches: false,
      addEventListener: vi.fn(),
      removeEventListener: vi.fn(),
    }));
  });

  afterEach(() => {
    activeWrapper?.unmount();
    activeWrapper = null;
    useNavigationStack().reset();
    serverStateQueryClient.clear();
    vi.unstubAllGlobals();
    HTMLElement.prototype.scrollIntoView = originalScrollIntoView;
    vi.useRealTimers();
  });

  const setupLongBranch = (length = 20) => {
    const state = chatState(1);
    state.branch = Array.from({ length }, (_, index) => ({
      id: index + 101, role: 'user', status: 'done',
    }));
    apiMocks.get.mockImplementation(async (path: string) => {
      if (path.endsWith('/settings')) return chatSettings();
      if (path === '/api/bff/chat-state/1') return state;
    });
    HTMLElement.prototype.scrollIntoView = vi.fn();
  };

  it('mounts only the tail, prepends above a stable anchor and keeps revealed messages when appending', async () => {
    setupLongBranch();
    let fire!: () => void;
    const disconnect = vi.fn();
    vi.stubGlobal('IntersectionObserver', class {
      constructor(notify: (entries: Partial<IntersectionObserverEntry>[]) => void) {
        fire = () => notify([{ isIntersecting: true }]);
      }
      observe() {}
      disconnect = disconnect;
    });
    const scroll = vi.fn();
    vi.stubGlobal('scrollBy', scroll);
    const { viewModel: vm } = await mountViewModel('/chats/1', undefined, true);
    await flushPromises();
    expect(vm.branch.value).toHaveLength(20);
    const numbers = () => activeWrapper!.findAll('.message-number').map((node) => node.text());
    expect(numbers()).toEqual(['#15', '#16', '#17', '#18', '#19', '#20']);
    const anchor = activeWrapper!.get('.message').element;
    vi.spyOn(anchor, 'getBoundingClientRect').mockReturnValueOnce({ top: -100 } as DOMRect)
      .mockReturnValueOnce({ top: 620 } as DOMRect);
    fire();
    await flushPromises();
    expect(numbers()[0]).toBe('#9');
    expect(scroll).toHaveBeenCalledWith(0, 720);
    expect(disconnect).toHaveBeenCalled();
    expect(activeWrapper!.findAll('.message')[6]!.element).toBe(anchor);
    vm.branch.value.push({ id: 121, role: 'assistant', status: 'generating' });
    await flushPromises();
    expect(numbers()[0]).toBe('#9');
    expect(numbers().at(-1)).toBe('#21');
    window.dispatchEvent(new Event('beforeprint'));
    await flushPromises();
    expect(numbers()).toHaveLength(21);
    window.dispatchEvent(new Event('afterprint'));
    await flushPromises();
    expect(numbers()).toHaveLength(13);
    vm.branch.value = vm.branch.value.slice(0, 3);
    await flushPromises();
    expect(numbers()).toEqual(['#1', '#2', '#3']);
  });

  it('anchors only the uncorrected expansion of late images above the reading area', async () => {
    setupLongBranch();
    vi.stubGlobal('scrollY', 500);
    vi.stubGlobal('innerHeight', 740);
    const scroll = vi.fn();
    vi.stubGlobal('scrollBy', scroll);
    const { viewModel: vm } = await mountViewModel('/chats/1', undefined, true);
    await flushPromises();
    await vm.messageWindow.showEarlier();
    const message = activeWrapper!.get('.message').element;
    const image = document.createElement('img');
    message.append(image);
    const load = (top: number, adjustment: number) => {
      image.classList.add('chat-image-pending');
      image.getBoundingClientRect = () => ({ top } as DOMRect);
      message.getBoundingClientRect = () => ({
        bottom: image.classList.contains('chat-image-pending') ? 230 : 230 + adjustment,
      } as DOMRect);
      image.dispatchEvent(new Event('load'));
      expect(image.classList.contains('chat-image-pending')).toBe(false);
    };
    load(79, 539.75);
    expect(scroll).toHaveBeenCalledWith(0, 540);
    load(-500, 0);
    load(400, 540);
    vi.stubGlobal('scrollY', 0);
    load(79, 540);
    expect(scroll).toHaveBeenCalledTimes(1);
  });

  it('jumps across a long branch without mounting the gap and pages forward from the target', async () => {
    setupLongBranch(108);
    const intersections = new Map<Element, () => void>();
    vi.stubGlobal('IntersectionObserver', class {
      constructor(private notify: (entries: Partial<IntersectionObserverEntry>[]) => void) {}
      observe(element: Element) {
        intersections.set(element, () => this.notify([{ isIntersecting: true, target: element }]));
      }
      disconnect() {}
    });
    const scrolled: string[] = [];
    HTMLElement.prototype.scrollIntoView = function () {
      scrolled.push(this.querySelector('.message-number')?.textContent || '');
    };
    const { viewModel: vm } = await mountViewModel('/chats/1', undefined, true);
    await vi.waitFor(() => expect(scrolled).toEqual(['#108']));
    const numbers = () => activeWrapper!.findAll('.message-number').map((node) => node.text());
    await vm.handleBranchItemClick(175);
    expect(scrolled.at(-1)).toBe('#75');
    expect(numbers()).toEqual(['#72', '#73', '#74', '#75', '#76', '#77']);
    const target = activeWrapper!.findAll('.message')[3]!.element;
    const later = target.parentElement!.lastElementChild!;
    await vi.waitFor(() => expect(intersections.has(later)).toBe(true));
    intersections.get(later)!();
    await flushPromises();
    expect(numbers().at(-1)).toBe('#83');
    expect(activeWrapper!.findAll('.message')[3]!.element).toBe(target);

    vm.branch.value.push({ id: 209, role: 'assistant', status: 'generating' });
    await flushPromises();
    expect(numbers().at(-1)).toBe('#83');
    window.dispatchEvent(new Event('beforeprint'));
    await flushPromises();
    expect(numbers()).toHaveLength(109);
    window.dispatchEvent(new Event('afterprint'));
    await flushPromises();
    expect(numbers()).toHaveLength(12);

    await vm.handleBranchItemClick(209);
    expect(scrolled.at(-1)).toBe('#109');
    expect(numbers()).toEqual(['#104', '#105', '#106', '#107', '#108', '#109']);
    expect(vm.messageWindow.remaining.value).toBe(0);
  });

  it('reveals a deferred message before scrolling from a deep link or a search hit', async () => {
    setupLongBranch();
    const scrolled: string[] = [];
    HTMLElement.prototype.scrollIntoView = function () {
      scrolled.push(this.querySelector('.message-number')?.textContent || '');
    };
    const { viewModel: vm, router } = await mountViewModel('/chats/1?focusMessage=108', undefined, true);
    await vi.waitFor(() => expect(scrolled).toEqual(['#8']));
    expect(router.currentRoute.value.query.focusMessage).toBeUndefined();
    await vm.handleSearchResultClick({ id: 102, role: 'user', content: 'hit' }, false);
    expect(scrolled).toEqual(['#8', '#2']);
    await vm.handleBranchItemClick(101);
    expect(scrolled).toEqual(['#8', '#2', '#1']);
    expect(vm.messageWindow.start.value).toBe(0);
  });

  it('shows historical configuration labels in message metadata and search hits after deletion', async () => {
    const state = chatState(1, 7);
    state.branch = [{
      id: 31, role: 'assistant', status: 'done',
      llm_configuration_id: null, llm_configuration_label_snapshot: 'Original Model',
    }];
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) {
        return Promise.resolve(chatSettings([{ id: 7, label: 'Renamed Model', enabled: true }]));
      }
      if (path === '/api/bff/chat-state/1') return Promise.resolve(state);
      return Promise.resolve(undefined);
    });
    const { viewModel } = await mountViewModel();
    await flushPromises();
    const message = viewModel.branch.value[0]!;

    expect(viewModel.messageMetaLabel(message)).toBe('Original Model');
    expect(viewModel.searchHitMeta({ ...message, content: 'Answer' })).toBe('Original Model');
    expect(viewModel.messageMetaLabel({ ...message, llm_configuration_id: 7 })).toBe('Original Model');
    expect(viewModel.messageMetaLabel({
      ...message, llm_configuration_id: 7, llm_configuration_label_snapshot: null,
    })).toBe('Renamed Model');
    expect(viewModel.messageMetaLabel({ ...message, role: 'user' })).toBe('User');
  });

  it('cancels stale in-chat searches and only runs queries with a usable prefix', async () => {
    vi.useFakeTimers();
    let resolveOld!: (data: unknown) => void;
    apiMocks.get.mockImplementation((path: string) => {
      if (path === '/api/bff/chat-state/1') return Promise.resolve(chatState(1));
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      if (path.includes('/chat-search/') && path.includes('q=older')) return new Promise((resolve) => { resolveOld = resolve; });
      return Promise.resolve(undefined);
    });
    const { viewModel: vm } = await mountViewModel();
    await flushPromises();
    const requests = () => apiMocks.get.mock.calls.filter(([path]) => path.includes('/chat-search/'));
    vm.branchSearchTerm.value = 'до 12';
    await flushPromises();
    await vi.advanceTimersByTimeAsync(200);
    expect(requests()).toHaveLength(0);
    vm.branchSearchTerm.value = 'older';
    await flushPromises();
    await vi.advanceTimersByTimeAsync(150);
    expect(requests()).toHaveLength(1);
    const previous = requests()[0][1].signal as AbortSignal;
    vm.branchSearchTerm.value = 'баз дан';
    await flushPromises();
    expect(previous.aborted).toBe(true);
    resolveOld({ active: [{ id: 123, content: 'Obsolete' }], inactive: [] });
    vm.branchSearchOrdered.value = true;
    await flushPromises();
    await vi.advanceTimersByTimeAsync(150);
    expect(requests()).toHaveLength(2);
    const params = new URL(requests()[1][0], 'http://localhost').searchParams;
    expect(params.get('q')).toBe('баз дан');
    expect(params.get('exact')).toBe('1');
    expect(vm.branchSearchResults.value.active).toEqual([]);
  });

  it.each(['reopen', 'load-first', 'poll-first', 'stale-projection'] as const)(
    'synchronizes independently loaded working details with the body cursor (%s)',
    async (race) => {
      vi.useFakeTimers();
      HTMLElement.prototype.scrollIntoView = vi.fn();
      const state = chatState(1);
      const descriptor = {
        content_id: -21001, sequence: 1, step_id: 200, step_sequence: 1,
        item_id: -101, item_sequence: 1, item_type: 'answer',
      };
      const content = (text: string, canonical = false) => ({
        items: [], media: [], parts: [{ ...descriptor, text,
          ...(canonical ? { item_id: 101, content_id: 21001 } : {}) }],
      });
      const details = (text: string, canonical = false) => ({
        message_id: 31, revision: `working-${text}`, selected_step_id: 200,
        steps: [{ id: 200, sequence: 1 }],
        step: { id: 200, sequence: 1, output_tokens: text.length, items: [{
          id: canonical ? 101 : -101, sequence: 1, type: 'answer',
          contents: [{ id: canonical ? 21001 : -21001, sequence: 1, kind: 'text', content_text: text }],
        }] },
      });
      const cursor = (text: string) => ({
        epoch: 'epoch', step: 200, sequence: 1, content: 1, offset: text.length,
      });
      const projection = (text: string, sync?: string | null) => ({
        message_id: 31, runtime: true, status: 'generating', phase: 'streaming',
        revision: `poll-${text}-${sync}`, content_revision: 'content', view_revision: `view-${sync}`,
        runtime_cursor: cursor(text), content: content(text),
        ...(sync ? { working_open: details(text) } : {}),
      });
      const delta = (from: string, suffix: string, sync: string) => ({
        message_id: 31, runtime: true, status: 'generating', phase: 'streaming',
        revision: `poll-${from + suffix}-${sync}`, content_revision: 'content', view_revision: `view-${sync}`,
        runtime_cursor: cursor(from + suffix),
        runtime_delta: { ...descriptor, from: from.length, to: from.length + suffix.length, text: suffix },
        runtime_summary: { id: 200, sequence: 1, output_tokens: (from + suffix).length },
      });
      state.active_generation_message_id = 31;
      state.branch = [{ id: 31, role: 'assistant', status: 'generating', content: content('A') }];
      const polls: Array<{ query: URLSearchParams; resolve: (payload: unknown) => void }> = [];
      const loads: Array<(payload: unknown) => void> = [];
      apiMocks.get.mockImplementation((path: string) => {
        if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
        if (path === '/api/bff/chat-state/1') return Promise.resolve(structuredClone(state));
        if (path.includes('/idle-state')) return Promise.resolve(undefined);
        if (path.includes('/31/working')) return new Promise((resolve) => { loads.push(resolve); });
        if (path.includes('/31/poll?')) return new Promise((resolve) => {
          polls.push({ query: new URL(path, 'http://localhost').searchParams, resolve });
        });
        return Promise.resolve(undefined);
      });
      const { viewModel } = await mountViewModel();
      await flushPromises();
      const bodyText = () => viewModel.branch.value[0]?.content?.parts[0]?.text;
      const inspectorText = () => viewModel.workingStateFor(31)?.selectedStep?.items?.[0]?.contents?.[0]?.content_text;
      const nextPoll = async () => {
        const count = polls.length;
        await vi.advanceTimersByTimeAsync(500);
        expect(polls).toHaveLength(count + 1);
        return polls.at(-1)!;
      };
      polls.at(-1)!.resolve(projection('A'));
      await flushPromises();
      viewModel.toggleWorking(31);
      loads.at(-1)!(details('A'));
      await flushPromises();
      const initial = await nextPoll();
      const initialSync = initial.query.get('working_sync')!;
      expect(initialSync).toBeTruthy();
      expect(initial.query.get('working_revision')).toBeNull();
      initial.resolve(projection('A', initialSync));
      await flushPromises();
      expect(inspectorText()).toBe('A');

      let stale: (typeof polls)[number] | undefined;
      if (race !== 'reopen') {
        stale = await nextPoll();
        expect(stale.query.get('working_revision')).toBe('working-A');
      }
      viewModel.toggleWorking(31);
      viewModel.toggleWorking(31);
      if (race === 'poll-first') {
        stale!.resolve(delta('A', 'B', initialSync));
        await flushPromises();
        expect(bodyText()).toBe('AB');
        expect(inspectorText()).toBe('A');
        // Polls made while /working is pending must not claim an inspector session.
        const loadingPoll = await nextPoll();
        expect(loadingPoll.query.has('working_step_id')).toBe(false);
        expect(loadingPoll.query.has('working_sync')).toBe(false);
        loadingPoll.resolve(projection('AB'));
        await flushPromises();
        loads.at(-1)!(details('A'));
      } else {
        loads.at(-1)!(details('AB'));
      }
      await flushPromises();
      if (stale && race !== 'poll-first') {
        stale.resolve(race === 'stale-projection' ? projection('A', initialSync) : delta('A', 'B', initialSync));
        await flushPromises();
        expect(inspectorText()).toBe('AB');
        expect(viewModel.workingStateFor(31)?.selectedStep?.output_tokens).toBe(2);
      }
      const synchronized = await nextPoll();
      const sync = synchronized.query.get('working_sync')!;
      expect(sync).toBeTruthy();
      expect(sync).not.toBe(initialSync);
      expect(synchronized.query.get('working_step_id')).toBe('200');
      // /working can have the same revision as the last poll yet a different cursor position.
      expect(synchronized.query.has('working_revision')).toBe(false);
      synchronized.resolve(projection('ABC', sync));
      await flushPromises();
      expect(bodyText()).toBe('ABC');
      expect(inspectorText()).toBe('ABC');
      const suffix = await nextPoll();
      expect(suffix.query.get('working_sync')).toBe(sync);
      expect(suffix.query.get('working_revision')).toBe('working-ABC');
      expect(JSON.parse(suffix.query.get('runtime_cursor')!).offset).toBe(3);
      suffix.resolve(delta('ABC', 'D', sync));
      await flushPromises();
      expect(bodyText()).toBe('ABCD');
      expect(inspectorText()).toBe('ABCD');

      const terminal = await nextPoll();
      state.active_generation_message_id = null;
      state.branch = [{ id: 31, role: 'assistant', status: 'done', content: content('Canonical', true) }];
      terminal.resolve({
        ...projection('Canonical', sync), status: 'done', runtime: false, runtime_cursor: null,
        content: content('Canonical', true), working_open: details('Canonical', true),
      });
      await flushPromises();
      // Settling reloads the inspector independently; durable IDs must win both paths.
      loads.at(-1)!(details('Canonical', true));
      await flushPromises();
      expect(bodyText()).toBe('Canonical');
      expect(inspectorText()).toBe('Canonical');
      expect(viewModel.branch.value[0]?.content?.parts[0]?.content_id).toBe(21001);
      expect(viewModel.workingStateFor(31)?.selectedStep?.items?.[0]?.id).toBe(101);
      const count = polls.length;
      await vi.advanceTimersByTimeAsync(1000);
      expect(polls).toHaveLength(count);
    }
  );

  it.each([false, true])('keeps the streaming answer visible across a soft reload (pending poll: %s)', async (pendingPoll) => {
    vi.useFakeTimers();
    HTMLElement.prototype.scrollIntoView = vi.fn();
    const state = chatState(1);
    const completed = {
      content_id: 101, sequence: 1, step_id: 100, step_sequence: 1,
      item_id: 101, item_sequence: 1, item_type: 'answer', text: 'Completed answer',
    };
    const streaming = {
      content_id: -21001, sequence: 1, step_id: 200, step_sequence: 2,
      item_id: -101, item_sequence: 1, item_type: 'answer', text: 'Streaming answer',
    };
    const working = {
      step_count: 2, latest_step_id: 200, latest_step_sequence: 2,
      latest_step_status: 'waiting_provider', completed_step_duration_ms: 100,
    };
    state.branch = [{
      id: 31, role: 'assistant', status: 'generating', working,
      content: { items: [], parts: [completed], media: [] },
    }];
    state.active_generation_message_id = 31;
    let stateRequests = 0;
    let resolveReload!: (payload: ChatStatePayload) => void;
    let resolvePoll!: (payload: unknown) => void;
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      if (path === '/api/bff/chat-state/1') {
        if (++stateRequests === 1) return Promise.resolve(structuredClone(state));
        return new Promise((resolve) => { resolveReload = resolve; });
      }
      if (path.includes('/idle-state')) return Promise.resolve({ revision: 'changed' });
      if (path.startsWith('/api/bff/chat-messages/31/poll?poll_protocol=cursor')) {
        return new Promise((resolve) => { resolvePoll = resolve; });
      }
      return Promise.resolve(undefined);
    });
    const { viewModel } = await mountViewModel('/chats/1', undefined, true);
    await flushPromises();
    expect(stateRequests).toBe(2);
    const poll = (text: string) => ({
      message_id: 31, runtime: true, status: 'generating', phase: 'streaming', working,
      revision: 'poll-1', content_revision: 'content-1', runtime_revision: 'runtime-1',
      content: { items: [], parts: [completed, { ...streaming, text }], media: [] },
    });
    resolvePoll(poll('Streaming answer'));
    await flushPromises();
    expect(activeWrapper!.findAll('.message-answer-part')).toHaveLength(2);
    const answerElement = activeWrapper!.findAll('.message-answer-part')[1]!.element;
    if (pendingPoll) await vi.advanceTimersByTimeAsync(500);

    const refreshed = structuredClone(state);
    refreshed.branch[0]!.content!.parts[0]!.text = 'Updated completed answer';
    refreshed.chat.note = 'Updated note';
    resolveReload(refreshed);
    await flushPromises();
    expect(viewModel.chatNote.value).toBe('Updated note');
    expect(activeWrapper!.text()).toContain('Updated completed answer');
    expect(activeWrapper!.text()).toContain('Streaming answer');
    expect(activeWrapper!.findAll('.message-answer-part')[1]!.element).toBe(answerElement);

    if (pendingPoll) {
      resolvePoll(poll('Stale in-flight answer'));
      await flushPromises();
      expect(activeWrapper!.text()).not.toContain('Stale in-flight answer');
    }
    await vi.advanceTimersByTimeAsync(500);
    expect(apiMocks.get.mock.calls.at(-1)?.[0]).toBe('/api/bff/chat-messages/31/poll?poll_protocol=cursor');
    resolvePoll(poll('Streaming answer continues'));
    await flushPromises();
    expect(activeWrapper!.text()).toContain('Streaming answer continues');
    expect(activeWrapper!.findAll('.message-answer-part')[1]!.element).toBe(answerElement);
  });

  it.each([false, true])('refetches rather than rolling polling back to an earlier step (refetch fails: %s)', async (refetchFails) => {
    vi.useFakeTimers();
    HTMLElement.prototype.scrollIntoView = vi.fn();
    const state = chatState(1);
    state.active_generation_message_id = 31;
    state.branch = [{
      id: 31, role: 'assistant', status: 'generating',
      working: { step_count: 1, latest_step_id: 100, latest_step_sequence: 1,
        latest_step_status: 'waiting_provider', completed_step_duration_ms: 0 },
      content: { items: [], parts: [], media: [] },
    }];
    let stateRequests = 0;
    let resolveReload!: (payload: ChatStatePayload) => void;
    let resolvePoll!: (payload: unknown) => void;
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      if (path === '/api/bff/chat-state/1') {
        if (++stateRequests === 1) return Promise.resolve(structuredClone(state));
        return new Promise((resolve) => { resolveReload = resolve; });
      }
      if (path.includes('/idle-state')) return Promise.resolve({ revision: 'changed' });
      if (path.startsWith('/api/bff/chat-messages/31/poll?poll_protocol=cursor')) {
        return new Promise((resolve) => { resolvePoll = resolve; });
      }
      return Promise.resolve(undefined);
    });
    const { viewModel } = await mountViewModel('/chats/1', undefined, true);
    await flushPromises();
    const consoleError = vi.spyOn(console, 'error').mockImplementation(() => {});
    const nextWorking = { step_count: 2, latest_step_id: 200, latest_step_sequence: 2,
      latest_step_status: 'waiting_provider', completed_step_duration_ms: 100 };
    resolvePoll({
      message_id: 31, runtime: true, status: 'generating', phase: 'streaming', working: nextWorking,
      content: { items: [], media: [], parts: [{
        content_id: -21001, sequence: 1, step_id: 200, step_sequence: 2,
        item_id: -101, item_sequence: 1, item_type: 'answer', text: 'Successor answer',
      }] },
    });
    await flushPromises();
    if (refetchFails) {
      apiMocks.get.mockImplementation((path: string) => {
        if (path === '/api/bff/chat-state/1') {
          stateRequests += 1;
          return Promise.reject(new Error('Refetch failed'));
        }
        return Promise.resolve(undefined);
      });
    }
    resolveReload(structuredClone(state));
    await flushPromises();
    expect(stateRequests).toBe(3);
    expect(activeWrapper!.text()).toContain('Successor answer');
    if (refetchFails) {
      expect(viewModel.loadError.value).toBe('Refetch failed');
      expect(consoleError).toHaveBeenCalled();
      return;
    }
    const nextState = structuredClone(state);
    nextState.branch[0]!.working = nextWorking;
    resolveReload(nextState);
    await flushPromises();
    expect(viewModel.branch.value[0]!.working?.latest_step_id).toBe(200);
    expect(activeWrapper!.text()).toContain('Successor answer');
  });

  it('ignores a soft reload superseded by a newer request', async () => {
    vi.useFakeTimers();
    const state = chatState(1);
    const pending: Array<(payload: ChatStatePayload) => void> = [];
    let stateRequests = 0;
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      if (path === '/api/bff/chat-state/1') {
        if (++stateRequests === 1) return Promise.resolve(structuredClone(state));
        return new Promise((resolve) => { pending.push(resolve); });
      }
      if (path.includes('/idle-state')) return Promise.resolve({ revision: 'changed' });
      return Promise.resolve(undefined);
    });
    const { viewModel } = await mountViewModel();
    await flushPromises();
    await vi.advanceTimersByTimeAsync(5_000);
    window.dispatchEvent(new Event('focus'));
    await flushPromises();
    expect(pending).toHaveLength(2);
    const newer = structuredClone(state);
    newer.chat.note = 'Newer note';
    pending[1]!(newer);
    await flushPromises();
    pending[0]!(structuredClone(state));
    await flushPromises();
    expect(viewModel.chatNote.value).toBe('Newer note');
  });

  it('does not let a delayed soft reload undo a branch switch', async () => {
    vi.useFakeTimers();
    const state = chatState(1);
    state.branch = [{ id: 10, role: 'assistant', status: 'done' }];
    let stateRequests = 0;
    let resolveReload!: (payload: ChatStatePayload) => void;
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      if (path === '/api/bff/chat-state/1') {
        if (++stateRequests === 1) return Promise.resolve(structuredClone(state));
        return new Promise((resolve) => { resolveReload = resolve; });
      }
      if (path.includes('/idle-state')) return Promise.resolve({ revision: 'changed' });
      return Promise.resolve(undefined);
    });
    const { viewModel } = await mountViewModel();
    await flushPromises();
    await vi.advanceTimersByTimeAsync(5_000);
    expect(stateRequests).toBe(2);
    apiMocks.post.mockResolvedValueOnce({ branch: [{ id: 20, role: 'assistant', status: 'done' }] });
    await viewModel.activateBranchHandler(20);
    resolveReload(structuredClone(state));
    await flushPromises();
    expect(viewModel.branch.value.map((message) => message.id)).toEqual([20]);
    await vi.advanceTimersByTimeAsync(5_000);
    expect(stateRequests).toBe(3);
    expect(apiMocks.get.mock.calls.filter(([path]) => path.includes('/idle-state')).at(-1)?.[0])
      .toBe('/api/bff/chat-state/1/idle-state?revision=revision-1');
  });

  it('keeps live inherited context separate and refreshes it on prefix revision changes', async () => {
    vi.useFakeTimers();
    const state = chatState(1);
    state.chat.history_read_only = true;
    state.branch = [{ id: 10, role: 'assistant', status: 'done', content: { items: [], parts: [], media: [] } }];
    state.fork_context = {
      status: 'available', live: true, read_only: true, revision: 'prefix-1',
      task: 'fork task', message_count: 1, step_count: 0,
    };
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      if (path === '/api/bff/chat-state/1') return Promise.resolve(structuredClone(state));
      if (path === '/api/bff/chat-state/2') return Promise.resolve(chatState(2));
      if (path.includes('/idle-state')) return Promise.resolve({ revision: 'changed-prefix' });
      return Promise.resolve(undefined);
    });
    const { viewModel, router } = await mountViewModel();
    await flushPromises();
    expect(viewModel.historyReadonly.value).toBe(true);
    expect(viewModel.sharedReadonly.value).toBe(false);
    expect(viewModel.canEdit.value).toBe(true);
    expect(viewModel.branch.value.map((message) => message.id)).toEqual([10]);
    expect(viewModel.forkContext.value?.task).toBe('fork task');
    expect(viewModel.activeGenerationId.value).toBeNull();
    viewModel.draft.value = 'follow-up';
    expect(viewModel.hasSendPayload.value).toBe(true);
    state.fork_context.revision = 'prefix-2';
    state.fork_context.message_count = 2;
    await vi.advanceTimersByTimeAsync(31_000);
    await flushPromises();
    expect(viewModel.forkContext.value?.revision).toBe('prefix-2');
    expect(viewModel.forkContext.value?.message_count).toBe(2);
    expect(viewModel.branch.value.map((message) => message.id)).toEqual([10]);
    await router.push('/chats/2');
    await flushPromises();
    expect(viewModel.forkContext.value).toBeNull();
    expect(viewModel.historyReadonly.value).toBe(false);
  });

  it('refreshes inherited defaults on reopening the library without discarding pinned drafts', async () => {
    const settings = chatSettings();
    settings.binding_options = [1, 2].map((id) => ({
      kind: 'bot_block', binding_id: id, target: { id: id + 10 }, name: `Block ${id}`, alias: null, sequence: id,
      base_enabled: true, effective_enabled: true, override_enabled: null, shadowed: false,
    }));
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(structuredClone(settings));
      if (path === '/api/bff/chat-state/1') return Promise.resolve(chatState(1));
      return Promise.resolve(undefined);
    });
    const { viewModel } = await mountViewModel();
    await flushPromises();
    viewModel.setBindingOverride({ kind: 'bot_block', binding_id: 1, enabled: false });
    viewModel.rightOpen.value = false;
    await flushPromises();
    settings.binding_options.forEach((row) => { row.base_enabled = false; row.effective_enabled = false; });
    viewModel.rightOpen.value = true;
    await flushPromises();
    expect(viewModel.bindingOptions.value.map((row) => [row.base_enabled, row.override_enabled])).toEqual([
      [false, false], [false, null],
    ]);
    expect(viewModel.chatTabDirty.value).toBe(true);
    expect(apiMocks.get.mock.calls.filter(([path]) => path.endsWith('/settings'))).toHaveLength(2);
  });

  it('refreshes both tool panels without reloading settings while the chat is unchanged', async () => {
    vi.useFakeTimers();
    const tool = { id: 12, name: 'Outlet', alias: 'outlet', type: 'outlet', outlet_online: false };
    const binding = { id: 1, alias: 'outlet', sequence: 0, tool_instance_id: tool.id };
    const settings = chatSettings();
    settings.active_tool_instances = [{ ...tool }];
    settings.active_tool_bindings = [{ ...binding, source: 'chat', tool_instance: { ...tool } }];
    settings.chat_tool_bindings = [{ ...binding, chat_id: 1, enabled: true }];
    settings.options.tool_instances = [{ ...tool }];
    settings.binding_options = [{
      kind: 'bot_tool', binding_id: 9, name: tool.name, alias: tool.alias, sequence: 0,
      base_enabled: false, effective_enabled: false, override_enabled: null, shadowed: false,
      target: { id: 13, type: tool.type, outlet_online: false },
    }];
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(settings);
      if (path === '/api/bff/chat-state/1') return Promise.resolve(chatState(1));
      if (path === '/api/bff/tools/status?ids=12%2C13') {
        return Promise.resolve({ tools: [{ id: 12, outlet_online: true }, { id: 13, outlet_online: true }] });
      }
      if (path === '/api/bff/tools/status?ids=12') {
        return Promise.resolve({ tools: [{ id: 12, outlet_online: true }] });
      }
      return Promise.resolve(undefined);
    });

    const { viewModel } = await mountViewModel();
    await flushPromises();
    viewModel.setChatToolBindingEnabled(1, false);
    expect(viewModel.chatTabDirty.value).toBe(true);
    await vi.advanceTimersByTimeAsync(30_000);

    expect(viewModel.activeToolBindings.value[0]?.tool_instance?.outlet_online).toBe(true);
    expect(viewModel.activeToolInstances.value[0]?.outlet_online).toBe(true);
    expect(viewModel.toolIsOnline(12)).toBe(true);
    expect(viewModel.chatToolBindings.value[0]?.enabled).toBe(false);
    expect(viewModel.bindingOptions.value[0].target).toMatchObject({ outlet_online: true });
    expect(viewModel.chatTabDirty.value).toBe(true);
    expect(apiMocks.get.mock.calls.filter(([path]) => path.endsWith('/settings'))).toHaveLength(1);
    expect(apiMocks.get.mock.calls.filter(([path]) => path === '/api/bff/chat-state/1')).toHaveLength(1);
    expect(apiMocks.get.mock.calls.filter(([path]) => path.startsWith('/api/bff/tools/status'))).toHaveLength(1);
    viewModel.rightOpen.value = false;
    await vi.advanceTimersByTimeAsync(30_000);
    expect(apiMocks.get.mock.calls.filter(([path]) => path.startsWith('/api/bff/tools/status')).map(([path]) => path))
      .toEqual(['/api/bff/tools/status?ids=12%2C13', '/api/bff/tools/status?ids=12']);
  });

  it('returns to the parent chat after opening a subchat from a stacked chat', async () => {
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      const match = path.match(/^\/api\/bff\/chat-state\/(\d+)$/u);
      return match ? Promise.resolve(chatState(Number(match[1]))) : Promise.resolve(undefined);
    });

    const { viewModel, router, previousRoute } = await mountViewModel('/chats/1', '/chats');
    if (!previousRoute) throw new Error('Missing previous chat list route');
    const stack = useNavigationStack();
    stack.markPendingPush(0);
    stack.commitPendingPush(previousRoute);

    await viewModel.openChat(2);
    expect(router.currentRoute.value.fullPath).toBe('/chats/2');

    router.back();
    await vi.waitFor(() => expect(router.currentRoute.value.fullPath).toBe('/chats/1'));
  });

  describe('archiving a chat', () => {
    const readState: ChatReadState = {
      activity_revision: 1, read_revision: 1, manual_unread: false,
      snoozed_until: null, state_version: 0, has_unread: false,
      is_unread: false, is_snoozed: false, is_archived: false,
    };

    beforeEach(() => {
      const state = chatState(1);
      state.chat!.read_state = readState;
      apiMocks.get.mockImplementation(async (path: string) => {
        if (path.endsWith('/settings')) return chatSettings();
        if (path === '/api/bff/chat-state/1') return state;
      });
    });

    it.each(['stacked', 'direct'] as const)('returns to the chat list after the archive succeeds (%s)', async (entry) => {
      const list = '/chats?view=inbox';
      const path = entry === 'stacked' ? '/chats/1' : `/chats/1?returnTo=${encodeURIComponent(list)}`;
      const { viewModel, router, previousRoute } = await mountViewModel(path, entry === 'stacked' ? list : undefined);
      if (previousRoute) {
        const stack = useNavigationStack();
        stack.markPendingPush(0);
        stack.commitPendingPush(previousRoute);
      }
      await flushPromises();

      let resolveArchive!: (payload: { read_state: ChatReadState }) => void;
      apiMocks.post.mockReturnValueOnce(new Promise((resolve) => { resolveArchive = resolve; }));
      const archive = viewModel.archiveChat();
      await flushPromises();
      expect(apiMocks.post).toHaveBeenCalledWith('/api/bff/chat-state/1/read-state',
        expect.objectContaining({ action: 'archive' }), expect.anything());
      expect(router.currentRoute.value.fullPath).toBe(path);

      resolveArchive({ read_state: { ...readState, is_archived: true, state_version: 1 } });
      await archive;
      await vi.waitFor(() => expect(router.currentRoute.value.fullPath).toBe(list));
    });

    it('keeps the chat open when archiving fails', async () => {
      const alert = vi.spyOn(window, 'alert').mockImplementation(() => {});
      apiMocks.post.mockRejectedValueOnce(new Error('Archive failed'));
      const { viewModel, router } = await mountViewModel();
      await flushPromises();

      await viewModel.archiveChat();

      expect(router.currentRoute.value.fullPath).toBe('/chats/1');
      expect(alert).toHaveBeenCalledWith('Archive failed');
      alert.mockRestore();
    });
  });

  it.each([
    { entry: 'direct', cached: false, settingsOrder: 'before' },
    { entry: 'direct', cached: false, settingsOrder: 'after' },
    { entry: 'list', cached: false, settingsOrder: 'before' },
    { entry: 'list', cached: false, settingsOrder: 'after' },
    { entry: 'direct', cached: true, settingsOrder: 'after' },
    { entry: 'list', cached: true, settingsOrder: 'after' },
  ] as const)(
    'immediately adds a block from $entry entry (cached: $cached) when settings return $settingsOrder the details',
    async ({ entry, cached, settingsOrder }) => {
      const blockDocument = {
        data: { type: 'knowledge-blocks', id: '42', attributes: { name: 'Created block' } },
      };
      let resolveSettings!: (payload: ChatSettingsStatePayload) => void;
      let resolveBlock!: (payload: typeof blockDocument) => void;
      let returning = false;
      apiMocks.get.mockImplementation((path: string) => {
        if (path.endsWith('/settings')) {
          return returning
            ? new Promise<ChatSettingsStatePayload>((resolve) => { resolveSettings = resolve; })
            : Promise.resolve(chatSettings());
        }
        if (path === '/api/bff/chat-state/1') return Promise.resolve(chatState(1));
        if (path.startsWith('/api/ash/knowledge-blocks/42')) {
          return returning
            ? new Promise<typeof blockDocument>((resolve) => { resolveBlock = resolve; })
            : Promise.resolve(blockDocument);
        }
        return Promise.resolve(undefined);
      });
      apiMocks.post.mockResolvedValue(blockDocument);

      let viewModel!: ChatViewModel;
      let editor!: ReturnType<typeof useCrudEditor<{ name: string }>>;
      const Chat = defineComponent({
        setup() {
          viewModel = useChatViewModel();
          return () => h('div', viewModel.chatBlocks.value.map((block) => viewModel.chatBlockName(block.block)));
        },
      });
      const Editor = defineComponent({
        setup() {
          editor = useCrudEditor({
            type: 'knowledge-blocks',
            basePath: '/api/ash/knowledge-blocks',
            indexPath: '/catalogs/knowledge-blocks',
            editPath: (id) => `/catalogs/knowledge-blocks/${id}`,
            defaultForm: () => ({ name: '' }),
            fromApi: (resource) => ({ name: String(resource.attributes?.name || '') }),
            toAttributes: (form) => ({ name: form.name }),
          });
          return () => h('div', 'Block editor');
        },
      });
      const router = createRouter({
        history: createMemoryHistory(),
        routes: [
          { path: '/chats', component: markRaw(defineComponent({ render: () => h('div', 'Chat list') })) },
          { path: '/chats/:id', component: Chat },
          {
            path: '/catalogs/knowledge-blocks/:id',
            component: Editor,
            meta: { stackEntityParams: ['id'] },
          },
        ],
      });
      const stack = useNavigationStack();
      router.afterEach((to, from) => {
        stack.commitPendingPush(from);
        if (stack.top.value?.route.fullPath === to.fullPath) stack.pop();
      });
      await router.push(entry === 'list' ? '/chats' : '/chats/1');
      activeWrapper = mount(StackRouterView, {
        global: { plugins: [router, [VueQueryPlugin, { queryClient: serverStateQueryClient }]] },
      });
      if (entry === 'list') {
        stack.markPendingPush(0);
        await router.push({ path: '/chats/1', state: { stack: true } });
      }
      await vi.waitFor(() => expect(viewModel.chatSettingsStatus.value).toBe('ready'));
      const originalViewModel = viewModel;

      const creation = viewModel.openNewBlock();
      await vi.waitFor(() => expect(editor?.isNew.value).toBe(true));
      editor.form.name = 'Created block';
      expect(await editor.save()).toBe(true);
      await flushPromises();
      expect(router.currentRoute.value.path).toBe('/catalogs/knowledge-blocks/42');

      if (!cached) {
        serverStateQueryClient.removeQueries({
          queryKey: serverStateKeys.detail('knowledge-blocks', 42, 'editor-document'),
          exact: true,
        });
      }
      returning = true;
      editor.goList();
      await vi.waitFor(() => {
        expect(resolveSettings).toBeTypeOf('function');
        if (!cached) expect(resolveBlock).toBeTypeOf('function');
      });
      await flushPromises();
      expect(viewModel).toBe(originalViewModel);
      expect(viewModel.chatBlocks.value).toEqual([
        expect.objectContaining({ block: 42, enabled: true, sequence: 0 }),
      ]);
      expect(viewModel.chatTabDirty.value).toBe(true);
      if (cached) {
        expect(resolveBlock).toBeUndefined();
        expect(activeWrapper.get('.stack-layer--active').text()).toContain('Created block');
      }
      const refreshedSettings = chatSettings();
      refreshedSettings.options.knowledge_blocks = [
        { id: 42, name: 'Created block', version: null, token_count: null },
      ];
      if (settingsOrder === 'before') {
        resolveSettings(refreshedSettings);
        await flushPromises();
        if (!cached) resolveBlock(blockDocument);
      } else {
        if (!cached) resolveBlock(blockDocument);
        await creation;
        resolveSettings(refreshedSettings);
      }
      await creation;
      await flushPromises();

      expect(viewModel.chatBlocks.value).toEqual([
        expect.objectContaining({ block: 42, enabled: true, sequence: 0 }),
      ]);
      expect(viewModel.chatTabDirty.value).toBe(true);
      expect(activeWrapper.get('.stack-layer--active').text()).toContain('Created block');
    }
  );

  it('shows the chat after the core response while settings are still pending', async () => {
    let resolveSettings!: (payload: ChatSettingsStatePayload) => void;
    const settingsRequest = new Promise<ChatSettingsStatePayload>((resolve) => {
      resolveSettings = resolve;
    });

    apiMocks.get.mockImplementation((path: string) => {
      if (path === '/api/bff/chat-state/1/settings') return settingsRequest;
      if (path === '/api/bff/chat-state/1') return Promise.resolve(chatState(1, 27));
      return Promise.resolve(undefined);
    });

    const { viewModel } = await mountViewModel();

    await vi.waitFor(() => expect(viewModel.loaded.value).toBe(true));
    expect(viewModel.chat.value?.id).toBe(1);
    expect(viewModel.selectedConfig.value).toBe(27);
    expect(viewModel.chatSettingsStatus.value).toBe('loading');
    expect(viewModel.loadError.value).toBe('');
    expect(apiMocks.get).toHaveBeenCalledWith(
      '/api/bff/chat-state/1',
      expect.objectContaining({ retry: false, signal: expect.any(AbortSignal) })
    );
    expect(apiMocks.get).toHaveBeenCalledWith(
      '/api/bff/chat-state/1/settings',
      expect.objectContaining({ retry: false, signal: expect.any(AbortSignal) })
    );

    await viewModel.openPromptModal();
    const settings = chatSettings();
    settings.compiled_prompt_text = '# Available tool instances\n\n---';
    settings.counters.prompt_token_count = 9;
    resolveSettings(settings);
    await flushPromises();
    expect(viewModel.chatSettingsStatus.value).toBe('ready');
    expect(viewModel.promptText.value).toBe(settings.compiled_prompt_text);
    expect(viewModel.promptTokenCount.value).toBe(9);
  });

  it('hydrates durable queued messages from the core chat state', async () => {
    const state = chatState(1);
    state.queued_messages = [
      {
        id: 91,
        chat_id: 1,
        kind: 'follow_up',
        status: 'blocked',
        anchor_message_id: 40,
        blocked_reason: 'generation_error',
        contents: [{ id: 911, sequence: 1, kind: 'text', content_text: 'Try once more' }],
      },
    ];
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      if (path === '/api/bff/chat-state/1') return Promise.resolve(state);
      return Promise.resolve(undefined);
    });

    const { viewModel } = await mountViewModel();
    await vi.waitFor(() => expect(viewModel.loaded.value).toBe(true));

    expect(viewModel.queuedMessages.value).toEqual(state.queued_messages);
    expect(viewModel.hasFollowUpBacklog.value).toBe(true);
  });

  it('shows an explicit recoverable state when secondary settings fail terminally', async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => undefined);
    apiMocks.get.mockImplementation((path: string) => {
      if (path === '/api/bff/chat-state/1/settings') {
        return Promise.reject(
          Object.assign(new Error('Settings are unavailable.'), { status: 400 })
        );
      }
      if (path === '/api/bff/chat-state/1') return Promise.resolve(chatState(1));
      return Promise.resolve(undefined);
    });

    const { viewModel } = await mountViewModel();

    await vi.waitFor(() => expect(viewModel.chat.value?.id).toBe(1));
    await flushPromises();
    expect(viewModel.loaded.value).toBe(true);
    expect(viewModel.loadError.value).toBe('');
    expect(viewModel.chatSettingsStatus.value).toBe('error');
    expect(viewModel.chatSettingsError.value).toBe('Settings are unavailable.');
    expect(warn).toHaveBeenCalledWith(
      'Failed to load secondary chat settings.',
      expect.any(Error)
    );

    apiMocks.get.mockImplementation((path: string) => {
      if (path === '/api/bff/chat-state/1/settings') {
        return Promise.resolve(chatSettings());
      }
      if (path === '/api/bff/chat-state/1') return Promise.resolve(chatState(1));
      return Promise.resolve(undefined);
    });
    viewModel.retryChatSettings();
    await vi.waitFor(() => expect(viewModel.chatSettingsStatus.value).toBe('ready'));
  });

  it('keeps the core configuration when settings arrive before the core chat', async () => {
    let resolveCore!: (payload: ChatStatePayload) => void;
    const configuration = {
      id: 27,
      label: 'Primary',
      enabled: true,
    } as ChatSettingsStatePayload['options']['llm_configurations'][number];

    apiMocks.get.mockImplementation((path: string) => {
      if (path === '/api/bff/chat-state/1/settings') {
        return Promise.resolve(chatSettings([configuration]));
      }
      if (path === '/api/bff/chat-state/1') {
        return new Promise<ChatStatePayload>((resolve) => {
          resolveCore = resolve;
        });
      }
      return Promise.resolve(undefined);
    });

    const { viewModel } = await mountViewModel();
    await vi.waitFor(() => expect(viewModel.chatSettingsStatus.value).toBe('ready'));

    resolveCore(chatState(1, 27));
    await vi.waitFor(() => expect(viewModel.chat.value?.id).toBe(1));

    expect(viewModel.selectedConfig.value).toBe(27);
    expect(viewModel.llmConfigurations.value).toEqual([configuration]);
  });

  it('aborts the previous initial request when the chat route changes', async () => {
    let firstCoreSignal: AbortSignal | undefined;

    apiMocks.get.mockImplementation(
      (path: string, options?: { signal?: AbortSignal }) => {
        if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
        if (path === '/api/bff/chat-state/2') return Promise.resolve(chatState(2));
        if (path === '/api/bff/chat-state/1') {
          firstCoreSignal = options?.signal;
          return new Promise<ChatStatePayload>((_resolve, reject) => {
            firstCoreSignal?.addEventListener(
              'abort',
              () => reject(new DOMException('The operation was aborted.', 'AbortError')),
              { once: true }
            );
          });
        }
        return Promise.resolve(undefined);
      }
    );

    const { viewModel, router } = await mountViewModel();
    await vi.waitFor(() => expect(firstCoreSignal).toBeDefined());

    await router.replace('/chats/2');
    await vi.waitFor(() => expect(viewModel.chat.value?.id).toBe(2));

    expect(firstCoreSignal?.aborted).toBe(true);
    expect(viewModel.loaded.value).toBe(true);
  });

  it('aborts the pending settings request when the core request fails', async () => {
    let settingsSignal: AbortSignal | undefined;

    apiMocks.get.mockImplementation(
      (path: string, options?: { signal?: AbortSignal }) => {
        if (path === '/api/bff/chat-state/1/settings') {
          settingsSignal = options?.signal;
          return new Promise<ChatSettingsStatePayload>(() => undefined);
        }
        if (path === '/api/bff/chat-state/1') {
          return Promise.reject(
            Object.assign(new Error('Core request failed.'), { status: 400 })
          );
        }
        return Promise.resolve(undefined);
      }
    );

    const { viewModel } = await mountViewModel();

    await vi.waitFor(() => expect(settingsSignal?.aborted).toBe(true));
    expect(viewModel.loaded.value).toBe(true);
    expect(viewModel.loadError.value).toBe('Core request failed.');
  });

  it('ignores a late initial response for the previous chat', async () => {
    const coreResolvers = new Map<number, (payload: ChatStatePayload) => void>();

    apiMocks.get.mockImplementation((path: string) => {
      const match = path.match(/^\/api\/bff\/chat-state\/(\d+)$/u);
      if (match) {
        const id = Number(match[1]);
        return new Promise<ChatStatePayload>((resolve) => {
          coreResolvers.set(id, resolve);
        });
      }
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      return Promise.resolve(undefined);
    });

    const { viewModel, router } = await mountViewModel();
    await vi.waitFor(() => expect(coreResolvers.has(1)).toBe(true));

    await router.replace('/chats/2');
    await vi.waitFor(() => expect(coreResolvers.has(2)).toBe(true));

    coreResolvers.get(2)?.(chatState(2));
    await vi.waitFor(() => expect(viewModel.chat.value?.id).toBe(2));

    coreResolvers.get(1)?.(chatState(1));
    await flushPromises();

    expect(viewModel.chat.value?.id).toBe(2);
    expect(viewModel.loaded.value).toBe(true);
  });

  it('compacts context in place and keeps the current chat after generation settles', async () => {
    vi.useFakeTimers();
    HTMLElement.prototype.scrollIntoView = vi.fn();
    const state = chatState(1);
    state.branch = [{ id: 10, role: 'user', status: 'done' }];
    apiMocks.get.mockImplementation((path: string) => {
      if (path.endsWith('/settings')) return Promise.resolve(chatSettings());
      if (path === '/api/bff/chat-state/1') return Promise.resolve(structuredClone(state));
      if (path.includes('/11/poll?')) return Promise.resolve({
        message_id: 11, status: 'done', active_generation_message_id: null,
      });
      return Promise.resolve(undefined);
    });
    const { viewModel, router } = await mountViewModel();
    await flushPromises();
    expect(viewModel.handoffDisabled.value).toBe(false);
    apiMocks.post.mockImplementation((path: string) => {
      if (path !== '/api/bff/chat-generation/1/handoff') return Promise.resolve(undefined);
      state.branch.push({
        id: 11, role: 'assistant', status: 'done', content: {
          parts: [{ content_id: 1, sequence: 1, item_type: 'handoff_message', text: 'Context summary' }],
          items: [], media: [],
        },
      });
      return Promise.resolve({
        branch: [...state.branch.slice(0, -1), { ...state.branch.at(-1), status: 'generating' }],
        generation: { message_id: 11 },
      });
    });

    await viewModel.handoffChat();
    await flushPromises();
    await vi.advanceTimersByTimeAsync(500);

    expect(apiMocks.post).toHaveBeenCalledWith('/api/bff/chat-generation/1/handoff', {});
    expect(router.currentRoute.value.fullPath).toBe('/chats/1');
    expect(viewModel.chat.value?.id).toBe(1);
    expect(viewModel.branch.value.map((message) => message.id)).toEqual([10, 11]);
    expect(viewModel.branch.value.at(-1)?.content?.parts[0]?.text).toBe('Context summary');
    expect(viewModel.handoffPending.value).toBe(false);
    expect(viewModel.activeGenerationId.value).toBeNull();
  });

  it('exports HTML independently and treats a canceled file save as non-error', async () => {
    const exportPayload = { schema_version: 1, selected_chat_id: 1, chats: [] };
    apiMocks.get.mockImplementation((path: string) => {
      if (path === '/api/bff/chat-state/1/settings') return Promise.resolve(chatSettings());
      if (path === '/api/bff/chat-state/1/export') return Promise.resolve(exportPayload);
      if (path === '/api/bff/chat-state/1') return Promise.resolve(chatState(1));
      return Promise.resolve(undefined);
    });
    exportMocks.build.mockResolvedValue({
      html: '<!doctype html>',
      blob: new Blob(['export']),
      filename: 'chat-export.html',
    });
    exportMocks.save.mockRejectedValue(new DOMException('Canceled', 'AbortError'));

    const { viewModel } = await mountViewModel();
    await vi.waitFor(() => expect(viewModel.loaded.value).toBe(true));

    await viewModel.exportChatHtml();

    expect(apiMocks.get).toHaveBeenCalledWith('/api/bff/chat-state/1/export', { timeoutMs: null });
    expect(exportMocks.build).toHaveBeenCalledWith(exportPayload);
    expect(exportMocks.save).toHaveBeenCalledWith(
      expect.any(Blob),
      'chat-export.html',
      'text/html;charset=utf-8'
    );
    expect(viewModel.exportHtmlSaving.value).toBe(false);
    expect(viewModel.exportHtmlError.value).toBe('');
  });

  it('shows a recoverable export error without closing sharing', async () => {
    apiMocks.get.mockImplementation((path: string) => {
      if (path === '/api/bff/chat-state/1/settings') return Promise.resolve(chatSettings());
      if (path === '/api/bff/chat-state/1/export') return Promise.reject(new Error('Export unavailable'));
      if (path === '/api/bff/chat-state/1') return Promise.resolve(chatState(1));
      return Promise.resolve(undefined);
    });
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => undefined);

    const { viewModel } = await mountViewModel();
    await vi.waitFor(() => expect(viewModel.loaded.value).toBe(true));
    viewModel.shareModalOpen.value = true;

    await viewModel.exportChatHtml();

    expect(viewModel.exportHtmlError.value).toBe('Export unavailable');
    expect(viewModel.exportHtmlSaving.value).toBe(false);
    expect(viewModel.shareModalOpen.value).toBe(true);
    expect(errorSpy).toHaveBeenCalledOnce();
  });
});


describe('chat read-state presence and manual intent', () => {
  let wrapper: VueWrapper;
  let runtime: ReturnType<typeof useChatReadStateRuntime>;
  let active: Ref<boolean>;
  let refresh: ReturnType<typeof vi.fn<() => Promise<void>>>;
  let visible: boolean;
  let focused: boolean;
  const state = (patch: Partial<ChatReadState> = {}): ChatReadState => ({
    activity_revision: 1, read_revision: 0, manual_unread: false,
    snoozed_until: null, state_version: 0, has_unread: true,
    is_unread: true, is_snoozed: false, ...patch,
  });
  const receive = async (next: ChatReadState) => {
    runtime.receiveSnapshot(next);
    await flushPromises();
  };
  const presence = async (next: boolean) => {
    visible = next;
    focused = next;
    document.dispatchEvent(new Event('visibilitychange'));
    await flushPromises();
  };

  beforeEach(() => {
    visible = true;
    focused = true;
    vi.spyOn(document, 'visibilityState', 'get').mockImplementation(() => visible ? 'visible' : 'hidden');
    vi.spyOn(document, 'hasFocus').mockImplementation(() => focused);
    apiMocks.post.mockReset();
    apiMocks.post.mockImplementation(async (_url, input) => ({ read_state: state({
      read_revision: input.action === 'read' ? input.observed_revision : 1,
      manual_unread: input.action !== 'read',
      state_version: input.expected_state_version + 1,
      snoozed_until: input.snoozed_until ?? null,
      has_unread: input.action !== 'read',
      is_unread: input.action !== 'read' && !input.snoozed_until,
      is_snoozed: Boolean(input.snoozed_until),
    }) }));
    active = ref(true);
    refresh = vi.fn().mockResolvedValue(undefined);
    wrapper = mount(defineComponent({
      setup() {
        runtime = useChatReadStateRuntime({ chatId: ref(1), active, refresh });
        return () => h('div');
      },
    }));
  });

  afterEach(() => {
    wrapper.unmount();
    vi.restoreAllMocks();
    vi.useRealTimers();
  });

  it('acknowledges only the displayed revision on entry', async () => {
    await receive(state());
    expect(apiMocks.post).toHaveBeenCalledWith('/api/bff/chat-state/1/read-state', {
      action: 'read', expected_state_version: 0, observed_revision: 1, explicit: true,
    }, expect.objectContaining({ retry: false }));
  });

  it('does not read a background result and refreshes before reading on return', async () => {
    await presence(false);
    await receive(state());
    expect(apiMocks.post).not.toHaveBeenCalled();
    await presence(true);
    expect(refresh).toHaveBeenCalledOnce();
    expect(apiMocks.post).not.toHaveBeenCalled();
    await receive(state());
    expect(apiMocks.post).toHaveBeenCalledOnce();
  });

  it('does not read a chat behind another stack layer', async () => {
    active.value = false;
    await receive(state());
    expect(apiMocks.post).not.toHaveBeenCalled();
    active.value = true;
    await flushPromises();
    expect(refresh).toHaveBeenCalledOnce();
    await receive(state());
    expect(apiMocks.post).toHaveBeenCalledOnce();
  });

  it('automatically reads a new displayed result without treating it as a new entry', async () => {
    await receive(state({ read_revision: 1, has_unread: false, is_unread: false }));
    await receive(state({ activity_revision: 2, read_revision: 1 }));
    expect(apiMocks.post).toHaveBeenLastCalledWith(expect.any(String), expect.objectContaining({
      observed_revision: 2, explicit: false,
    }), expect.anything());
  });

  it('keeps a manual unread mark through refreshes and new results until re-entry', async () => {
    await receive(state());
    await runtime.markUnread();
    apiMocks.post.mockClear();
    await receive(state({ activity_revision: 2, read_revision: 1, manual_unread: true, state_version: 2 }));
    expect(apiMocks.post).not.toHaveBeenCalled();
    expect(runtime.isUnread.value).toBe(true);
    await presence(false);
    await presence(true);
    await receive(state({ activity_revision: 2, read_revision: 1, manual_unread: true, state_version: 2 }));
    expect(apiMocks.post).toHaveBeenCalledOnce();
  });

  it('does not undo a manual unread mark received from another device', async () => {
    await receive(state({ read_revision: 1, has_unread: false, is_unread: false }));
    await receive(state({ manual_unread: true, read_revision: 1, state_version: 1 }));
    expect(apiMocks.post).not.toHaveBeenCalled();
  });

  it('does not retry a conflicted read with a newer manual state version', async () => {
    apiMocks.post.mockRejectedValueOnce({ status: 409 });
    await receive(state());
    await receive(state({ manual_unread: true, state_version: 1 }));
    expect(apiMocks.post).toHaveBeenCalledOnce();
  });

  it('never acknowledges a newer revision learned only from a mutation response', async () => {
    apiMocks.post.mockResolvedValueOnce({ read_state: state({ activity_revision: 3, read_revision: 1, state_version: 1 }) });
    await receive(state());
    await receive(state({ activity_revision: 2, read_revision: 1, state_version: 1 }));
    expect(apiMocks.post).toHaveBeenLastCalledWith(expect.any(String), expect.objectContaining({ observed_revision: 2 }), expect.anything());
  });

  it('recovers a failed entry acknowledgement without discarding manual state semantics', async () => {
    vi.useFakeTimers();
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    apiMocks.post.mockRejectedValueOnce(new Error('offline'));
    runtime.receiveSnapshot(state({ manual_unread: true }));
    await vi.advanceTimersByTimeAsync(0);
    expect(apiMocks.post).toHaveBeenCalledOnce();
    await vi.advanceTimersByTimeAsync(2_000);
    expect(apiMocks.post).toHaveBeenCalledTimes(2);
    expect(apiMocks.post).toHaveBeenLastCalledWith(expect.any(String), expect.objectContaining({ explicit: true, expected_state_version: 0 }), expect.anything());
  });

  it('does not replay a failed entry over a newer remote manual intent', async () => {
    vi.useFakeTimers();
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    apiMocks.post.mockRejectedValueOnce(new Error('offline'));
    runtime.receiveSnapshot(state({ manual_unread: true }));
    await vi.advanceTimersByTimeAsync(0);
    runtime.receiveSnapshot(state({ manual_unread: true, state_version: 1 }));
    await vi.advanceTimersByTimeAsync(2_100);
    expect(apiMocks.post).toHaveBeenCalledOnce();
  });

  it('shows a snoozed chat at the deadline without immediately reading it', async () => {
    await receive(state());
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2030-01-01T12:00:00Z'));
    await runtime.snooze('2030-01-01T13:00:00Z');
    expect(runtime.isSnoozed.value).toBe(true);
    expect(runtime.isUnread.value).toBe(false);
    apiMocks.post.mockClear();
    await vi.advanceTimersByTimeAsync(3_600_100);
    expect(runtime.isSnoozed.value).toBe(false);
    expect(runtime.isUnread.value).toBe(true);
    expect(apiMocks.post).not.toHaveBeenCalled();
  });
});
