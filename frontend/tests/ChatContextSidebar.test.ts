import { mount } from '@vue/test-utils';

import ChatContextSidebar from '@/features/chat/components/ChatContextSidebar.vue';
import type { ActiveToolBinding } from '@/features/chat/types';
import { setPreferredLocale } from '@/i18n';

const binding = (id: number, name: string): ActiveToolBinding => ({
  id,
  source: 'chat',
  alias: `tool_${id}`,
  sequence: id,
  tool_instance_id: id,
  enabled: true,
  tool_instance: {
    id,
    name,
    alias: `tool_${id}`,
    type: 'ssh',
  },
});

const mountSidebar = (activeToolBindings: ActiveToolBinding[]) =>
  mount(ChatContextSidebar, {
    props: {
      isMobile: false,
      leftTab: 'prompt',
      isAgentHistoryMode: false,
      agentContextTokenCount: null,
      promptTokenCount: 0,
      historyTokenCount: 0,
      totalTokenCount: 0,
      showContextUsageIndicator: false,
      contextUsagePercentRounded: 0,
      contextUsageTitle: '',
      isContextSoftLimitReached: false,
      contextUsagePercent: 0,
      branchSearchTerm: '',
      hasBranchSearch: false,
      branchSearchLoading: false,
      branchSearchError: '',
      branchSearchResults: { active: [], inactive: [] },
      branch: [],
      linkedBlocks: [],
      sourceLabels: {},
      botToolsLoading: false,
      botToolsError: '',
      activeToolBindings,
      formatStepMetric: String,
      searchHitMeta: () => '',
      messageMetaLabel: () => '',
      messageText: () => '',
      preview: (text: string) => text,
      hasBlockVersion: () => false,
      formatBlockVersion: () => '',
    },
  });

describe('ChatContextSidebar tool list', () => {
  afterEach(() => setPreferredLocale(null));

  it('renders active tool bindings and keeps rows openable', async () => {
    setPreferredLocale('ru');
    const wrapper = mountSidebar([
      binding(11, 'Background tool'),
      binding(12, 'Another tool'),
    ]);

    const rows = wrapper.findAll('.tool-binding-list-item');
    expect(rows).toHaveLength(2);

    await rows[0].get('.tool-binding-list-item__body').trigger('click');
    expect(wrapper.emitted('open-context-tool-editor')).toEqual([[11]]);
  });
});


describe('search within a chat', () => {
  afterEach(() => setPreferredLocale(null));

  it('hides annotations in answer snippets and titles without filtering user input', async () => {
    const content = 'Result\uE200cite\uE202turn1search2\uE201';
    const wrapper = mountSidebar([]);
    await wrapper.setProps({
      leftTab: 'messages', branchSearchTerm: 'Result', hasBranchSearch: true,
      branchSearchResults: {
        active: [{ id: 1, role: 'assistant', content, snippet: 'Result\uE200cite\uE202turn1' }],
        inactive: [{ id: 2, role: 'user', content }],
      },
    });
    const snippets = wrapper.findAll('.branch-item-snippet');
    expect(snippets[0].text()).toBe('Result');
    expect(snippets[0].attributes('title')).toBe('Result');
    expect(snippets[0].get('mark').text()).toBe('Result');
    expect(snippets[1].text()).toBe(content);
    wrapper.unmount();
  });

  it('explains short queries and exposes the ordered toggle in the selected language', async () => {
    setPreferredLocale('ru');
    const wrapper = mountSidebar([]);
    await wrapper.setProps({ leftTab: 'messages', branchSearchTerm: 'до 12', hasBranchSearch: true });
    expect(wrapper.text()).toContain('Введите слово хотя бы из трёх букв или цифр.');
    expect(wrapper.text()).not.toContain('No matches found.');
    const toggle = wrapper.get('.chat-search-order');
    expect(toggle.text()).toBe('');
    expect(toggle.find('svg').exists()).toBe(true);
    expect(toggle.attributes('aria-label')).toBe('Слова подряд');
    expect(toggle.attributes('aria-pressed')).toBe('false');
    await toggle.trigger('click');
    expect(wrapper.emitted('update:branchSearchOrdered')).toEqual([[true]]);
  });
});
