import { flushPromises, mount } from '@vue/test-utils';
import { QueryClient, VueQueryPlugin } from '@tanstack/vue-query';
import { defineComponent, h, nextTick, ref } from 'vue';
import { createMemoryHistory, createRouter } from 'vue-router';

const apiMocks = vi.hoisted(() => ({
  get: vi.fn(),
  jsonApiList: vi.fn(),
}));

vi.mock('@/api/client', () => ({
  api: {
    get: apiMocks.get,
  },
}));

vi.mock('@/api/jsonApi', async () => {
  const actual = await vi.importActual<typeof import('@/api/jsonApi')>('@/api/jsonApi');
  return {
    ...actual,
    jsonApiList: apiMocks.jsonApiList,
  };
});

import ChatsIndexView from '@/views/ChatsIndexView.vue';
import { provideStackLayer } from '@/features/stack/useStackLayer';

describe('ChatsIndexView stack navigation', () => {
  beforeEach(() => {
    apiMocks.get.mockReset().mockImplementation(async (path: string) => {
      if (path.startsWith('/api/bff/chat-list?')) {
        return {
          chats: [],
          sections: Object.fromEntries(['drafts', 'unread', 'working', 'other'].map((section) => [section, { ids: [], page: { number: 1, per_page: 20, total: 0, has_next: false } }])),
          view_counts: { inbox: 27, archive: 0 },
          stats: { total_chats: 0, no_bot_chat_count: 0, no_bot_last_activity_at: null, bots: [] },
          idle_revision: 'revision-1',
        };
      }

      return undefined;
    });
    apiMocks.jsonApiList.mockResolvedValue({ data: [] });
    vi.stubGlobal(
      'matchMedia',
      vi.fn(() => ({
        matches: false,
        media: '',
        onchange: null,
        addListener: vi.fn(),
        removeListener: vi.fn(),
        addEventListener: vi.fn(),
        removeEventListener: vi.fn(),
        dispatchEvent: vi.fn(),
      }))
    );
  });

  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it.each([
    { sections: ['other'], headings: ['Other chats 1'] },
    { sections: ['unread', 'other'], headings: ['Unread 1', 'Other chats 1'] },
    { sections: ['working', 'other'], headings: ['Working chats 1', 'Other chats 1'] },
    { sections: ['unread'], headings: ['Unread 1'] },
    { sections: ['working'], headings: ['Working chats 1'] },
  ])('shows appropriate headings for $sections', async ({ sections, headings }) => {
    apiMocks.get.mockImplementation(async (path: string) => {
      if (!path.startsWith('/api/bff/chat-list?')) return undefined;
      const chats = sections.map((section) => ({
        id: ['unread', 'working', 'other'].indexOf(section) + 1,
        title: `${section} chat`,
        read_state: { is_unread: section === 'unread' },
        active_generation_message_id: section === 'working' ? 42 : null,
      }));
      return {
        chats,
        sections: Object.fromEntries(['drafts', 'unread', 'working', 'other'].map((section) => {
          const ids = sections.includes(section) ? [chats[sections.indexOf(section)].id] : [];
          return [section, { ids, page: { number: 1, per_page: 20, total: ids.length, has_next: false } }];
        })),
        idle_revision: 'revision-1',
      };
    });
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [{ path: '/chats', component: { template: '<div />' } }],
    });
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    await router.push('/chats');
    await router.isReady();
    const wrapper = mount(ChatsIndexView, {
      global: {
        plugins: [router, [VueQueryPlugin, { queryClient }]],
        stubs: {
          BotSelectorModal: true,
          ChatBotFiltersPanel: true,
          ChatListRow: true,
          InitialRoutePlaceholder: true,
          PullToRefresh: { template: '<div><slot /></div>' },
          StackToolbarTeleport: { template: '<div><slot /></div>' },
          SvgIcon: true,
        },
      },
    });

    try {
      await flushPromises();
      expect(wrapper.findAll('.chat-section').map((section) => section.attributes('data-section'))).toEqual(sections);
      expect(wrapper.findAll('chat-list-row-stub')).toHaveLength(sections.length);
      expect(wrapper.findAll('.chat-section__heading').map((heading) => heading.text())).toEqual(headings);
    } finally {
      wrapper.unmount();
      queryClient.clear();
    }
  });

  it('distinguishes first drafts from message previews in chat rows', async () => {
    apiMocks.get.mockImplementation(async (path: string) => {
      if (!path.startsWith('/api/bff/chat-list?')) return undefined;
      return {
        chats: [
          { id: 1, has_draft: true, draft_preview: 'Unsent first message', message_count: 0 },
          { id: 2, first_message_preview: 'Sent first message', first_message_role: 'user', has_draft: true, message_count: 1 },
          { id: 3, has_draft: true, draft_preview: null, message_count: 0 },
        ],
        sections: Object.fromEntries(['drafts', 'unread', 'working', 'other'].map((section) => {
          const ids = section === 'drafts' ? [1, 2, 3] : [];
          return [section, { ids, page: { number: 1, per_page: 20, total: ids.length, has_next: false } }];
        })),
        idle_revision: 'revision-1',
      };
    });
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [{ path: '/chats/:id?', component: { template: '<div />' } }],
    });
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    await router.push('/chats');
    await router.isReady();
    const wrapper = mount(ChatsIndexView, {
      global: {
        plugins: [router, [VueQueryPlugin, { queryClient }]],
        stubs: {
          BotSelectorModal: true,
          ChatBotFiltersPanel: true,
          InitialRoutePlaceholder: true,
          PullToRefresh: { template: '<div><slot /></div>' },
          StackToolbarTeleport: { template: '<div><slot /></div>' },
          SvgIcon: true,
        },
      },
    });

    try {
      await flushPromises();
      const rows = wrapper.findAll('.chat-list-row');
      expect(rows).toHaveLength(3);
      expect(rows[0].find('.chat-preview--draft').text()).toBe('Draft: Unsent first message');
      expect(rows[0].find('.chat-preview--user').exists()).toBe(false);
      expect(rows[1].find('.chat-preview--user').text()).toBe('Sent first message');
      expect(rows[1].find('.chat-preview--draft').exists()).toBe(false);
      expect(rows[2].find('.chat-first-preview').exists()).toBe(false);
    } finally {
      wrapper.unmount();
      queryClient.clear();
    }
  });

  it('fully reloads the list when it becomes active after closing a chat', async () => {
    const active = ref(true);
    const presented = ref(true);
    const Host = defineComponent({
      setup() {
        provideStackLayer({
          active,
          presented,
          depth: ref(0),
          setReady: vi.fn(),
        });
        return () => h(ChatsIndexView);
      },
    });
    const router = createRouter({
      history: createMemoryHistory(),
      routes: [{ path: '/chats', name: 'chats', component: { template: '<div />' } }],
    });
    const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
    await router.push('/chats');
    await router.isReady();

    const wrapper = mount(Host, {
      global: {
        plugins: [router, [VueQueryPlugin, { queryClient }]],
        stubs: {
          BotSelectorModal: true,
          ChatBotFiltersPanel: true,
          ChatListRow: true,
          InitialRoutePlaceholder: true,
          PullToRefresh: { template: '<div><slot /></div>' },
          StackToolbarTeleport: { template: '<div><slot /></div>' },
          SvgIcon: true,
        },
      },
    });

    const fullListRequests = () =>
      apiMocks.get.mock.calls.filter(([path]) => String(path).startsWith('/api/bff/chat-list?'));

    await vi.waitFor(() => expect(fullListRequests()).toHaveLength(1));

    const folderButtons = () => wrapper.findAll('.chat-inbox-views__option');
    expect(folderButtons().map((button) => button.text())).toEqual(['Inbox27', 'Archive0']);

    apiMocks.get.mockResolvedValueOnce({ chats: [], view_counts: { inbox: 26, archive: 1 } });
    active.value = false;
    await nextTick();
    active.value = true;
    await nextTick();
    await flushPromises();

    await vi.waitFor(() => expect(fullListRequests()).toHaveLength(2));
    expect(folderButtons().map((button) => button.text())).toEqual(['Inbox26', 'Archive1']);

    wrapper.unmount();
    queryClient.clear();
  });
});
