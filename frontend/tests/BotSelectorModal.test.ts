import { enableAutoUnmount, mount } from '@vue/test-utils';
import BotSelectorModal from '@/components/BotSelectorModal.vue';
import { useBotSortPreference } from '@/features/bots/model/useBotSortPreference';

enableAutoUnmount(afterEach);

const bots = [
  { id: 1, name: 'Zulu', sort_activity_at: '2026-02-01' },
  { id: 2, name: 'Alpha', sort_activity_at: '2026-01-01' },
];
const pinnedOption = { id: 'same_chat', name: '⧉ (No bot)' };
const global = { stubs: { teleport: true } };

describe('BotSelectorModal', () => {
  beforeEach(() => {
    useBotSortPreference().value = 'name';
  });

  it.each(['name', 'recent_activity'] as const)('defaults to the first bot in %s order', (mode) => {
    useBotSortPreference().value = mode;
    const wrapper = mount(BotSelectorModal, { props: { bots, modelValue: '' }, global });
    const names = mode === 'name' ? ['Alpha', 'Zulu'] : ['Zulu', 'Alpha'];
    expect(wrapper.findAll('label').map((row) => row.text())).toEqual([...names, '(No bot)']);
    expect(wrapper.get('.bot-selector-option--selected').text()).toBe(names[0]);
    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter' }));
    expect(wrapper.emitted('save')).toEqual([[mode === 'name' ? 2 : 1]]);
  });

  it('keeps the copy option first and honors a preferred bot or copy selection', async () => {
    const wrapper = mount(BotSelectorModal, { props: { bots, pinnedOption, modelValue: '' }, global });
    const selected = () => wrapper.get('.bot-selector-option--selected').text();
    expect(selected()).toBe('Alpha');
    await wrapper.setProps({ modelValue: 1 });
    expect(selected()).toBe('Zulu');
    await wrapper.setProps({ modelValue: 'same_chat' });
    await wrapper.get('.sort-toggle').trigger('click');
    expect(wrapper.findAll('label').map((row) => row.text())).toEqual(['⧉ (No bot)', 'Zulu', 'Alpha', '(No bot)']);
    expect(selected()).toBe('⧉ (No bot)');
  });

  it('requires an explicit choice without bots and preserves it when bots load', async () => {
    const wrapper = mount(BotSelectorModal, { props: { bots: [], modelValue: '' }, global });
    expect(wrapper.find('input:checked').exists()).toBe(false);
    expect(wrapper.get('button.primary').attributes('disabled')).toBeDefined();
    window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter' }));
    expect(wrapper.emitted('save')).toBeUndefined();
    await wrapper.get('input').setValue();
    await wrapper.setProps({ bots });
    await wrapper.get('button.primary').trigger('click');
    expect(wrapper.emitted('save')).toEqual([['']]);
  });
});
