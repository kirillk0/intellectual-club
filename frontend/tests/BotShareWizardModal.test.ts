import { mount } from '@vue/test-utils';
import BotShareWizardModal from '@/components/BotShareWizardModal.vue';

const initial = {
  group_ids: [3], tool_sharing: { 10: true }, block_sharing: { 20: false },
  tool_bindings: [{ id: 10, name: 'Mail', alias: 'gmail', enabled: false }],
  block_bindings: [{ id: 20, name: 'API notes', alias: null, enabled: false }],
};
const mountWizard = () => mount(BotShareWizardModal, {
  props: {
    open: true,
    groups: [{ id: 3, name: 'Group' }],
    initial,
    hasUnsavedBindings: true,
  },
  global: { stubs: { ModalWindow: { emits: ['submit', 'cancel'], template: '<div><slot /></div>' } } },
});

describe('bot sharing', () => {
  it('requires confirmation even when the only published binding is disabled by default', async () => {
    const wrapper = mountWizard();
    expect(wrapper.get('button.primary').attributes('disabled')).toBeDefined();
    // Confirmation is reachable from Groups as well as Tools and Blocks.
    await wrapper.get('label.card input').setValue(true);
    await wrapper.get('button.primary').trigger('click');
    expect(wrapper.emitted('save')).toEqual([[{ tool_sharing: {}, block_sharing: {} }]]);
    wrapper.unmount();
  });

  it('displays current persisted bindings and sends only changed publication flags', async () => {
    const wrapper = mountWizard();
    const tabs = wrapper.findAll('button.tab');
    await tabs[1]!.trigger('click');
    expect(wrapper.text()).toContain('Mail (gmail)');
    expect(wrapper.text()).toContain('Off by default');
    await wrapper.get('.share-binding input').setValue(false);
    expect(wrapper.find('label.card').exists()).toBe(false);
    await tabs[2]!.trigger('click');
    expect(wrapper.text()).not.toContain('Unsaved');
    await wrapper.get('.share-binding input').setValue(true);
    expect(wrapper.text()).toContain('API notes');
    expect(wrapper.get<HTMLInputElement>('.share-binding input').element.checked).toBe(true);
    await wrapper.get('label.card input').setValue(true);
    await wrapper.get('button.primary').trigger('click');
    expect(wrapper.emitted('save')).toEqual([[{ tool_sharing: { 10: false }, block_sharing: { 20: true } }]]);
    wrapper.unmount();
  });
  it('only replaces groups after an explicit edit and includes the observed membership', async () => {
    const wrapper = mountWizard();
    await wrapper.get('.share-list input').setValue(false);
    await wrapper.get('button.primary').trigger('click');
    expect(wrapper.emitted('save')).toEqual([[{ group_ids: [], expected_group_ids: [3], tool_sharing: {}, block_sharing: {} }]]);
    wrapper.unmount();
  });

  it('never offers to publish a binding whose target is unavailable', async () => {
    const wrapper = mountWizard();
    await wrapper.setProps({ initial: { ...initial, block_bindings: [{ id: 20, name: null, alias: null, enabled: false }] } });
    await wrapper.findAll('button.tab')[2]!.trigger('click');
    expect(wrapper.text()).toContain('Binding details unavailable');
    expect(wrapper.get('.share-binding input').attributes('disabled')).toBeDefined();
    wrapper.unmount();
  });
});
