import { flushPromises, mount, type VueWrapper } from '@vue/test-utils';
import { QueryClient, VueQueryPlugin } from '@tanstack/vue-query';
import { setPreferredLocale } from '@/i18n';
import TagInlineForm from '@/components/TagInlineForm.vue';
import KnowledgeTagsManagerPanel from '@/components/KnowledgeTagsManagerPanel.vue';
import LlmConfigurationTagsManagerPanel from '@/components/LlmConfigurationTagsManagerPanel.vue';

const apiMocks = vi.hoisted(() => ({
  jsonApiList: vi.fn(),
  jsonApiCreate: vi.fn(),
  jsonApiUpdate: vi.fn(),
  jsonApiDelete: vi.fn(),
}));

vi.mock('@/api/jsonApi', async () => {
  const actual = await vi.importActual<typeof import('@/api/jsonApi')>('@/api/jsonApi');
  return {
    ...actual,
    jsonApiList: apiMocks.jsonApiList,
    jsonApiCreate: apiMocks.jsonApiCreate,
    jsonApiUpdate: apiMocks.jsonApiUpdate,
    jsonApiDelete: apiMocks.jsonApiDelete,
  };
});

let wrapper: VueWrapper | null = null;
let queryClient: QueryClient | null = null;

function createTestQueryClient() {
  queryClient = new QueryClient({
    defaultOptions: {
      queries: { retry: false },
    },
  });
  return queryClient;
}

beforeEach(() => {
  setPreferredLocale('en');
  apiMocks.jsonApiList.mockReset();
  apiMocks.jsonApiCreate.mockReset();
  apiMocks.jsonApiUpdate.mockReset();
  apiMocks.jsonApiDelete.mockReset();
});

afterEach(() => {
  wrapper?.unmount();
  wrapper = null;
  queryClient?.clear();
  queryClient = null;
  document.body.innerHTML = '';
  setPreferredLocale(null);
});

describe('TagInlineForm', () => {
  it('renders compact icon buttons in create mode and handles Escape, submit, busy, and ru localization', async () => {
    wrapper = mount(TagInlineForm, {
      props: {
        modelValue: '',
        mode: 'create',
        placeholder: 'Child tag',
        ariaLabel: 'Add child tag',
        contextPrefix: 'Parent',
        contextValue: 'MLRPE ds',
      },
    });

    expect(wrapper.find('.tag-inline-form__context').text()).toContain('Parent:');
    expect(wrapper.find('.tag-inline-form__context').text()).toContain('MLRPE ds');
    expect(wrapper.find('.tag-inline-form__context').attributes('title')).toBe('Parent: MLRPE ds');

    const input = wrapper.find<HTMLInputElement>('input');
    expect(input.attributes('placeholder')).toBe('Child tag');
    expect(input.attributes('aria-label')).toBe('Add child tag');

    const submitButton = wrapper.find<HTMLButtonElement>('button[type="submit"]');
    const cancelButton = wrapper.find<HTMLButtonElement>('button[type="button"]');
    expect(submitButton.element.disabled).toBe(true);
    expect(submitButton.attributes('aria-label')).toBe('Create');
    expect(cancelButton.attributes('aria-label')).toBe('Cancel');

    await wrapper.find('form').trigger('keydown.esc');
    expect(wrapper.emitted('cancel')).toHaveLength(1);

    await wrapper.setProps({ modelValue: 'Subtag' });
    expect(submitButton.element.disabled).toBe(false);

    await wrapper.find('form').trigger('submit');
    expect(wrapper.emitted('submit')).toHaveLength(1);

    await wrapper.setProps({ loading: true });
    expect(submitButton.element.disabled).toBe(true);
    expect(cancelButton.element.disabled).toBe(true);
    expect(submitButton.attributes('aria-label')).toBe('Creating…');
    expect(submitButton.find('.crud-button-spinner').exists()).toBe(true);

    await wrapper.find('form').trigger('keydown.esc');
    expect(wrapper.emitted('cancel')).toHaveLength(1);

    setPreferredLocale('ru');
    await wrapper.vm.$nextTick();
    expect(wrapper.find('.tag-inline-form__context').attributes('title')).toBe('Родитель: MLRPE ds');
    expect(input.attributes('placeholder')).toBe('Дочерний тег');
    expect(submitButton.attributes('aria-label')).toBe('Создание…');
    expect(cancelButton.attributes('aria-label')).toBe('Отмена');
  });

  it('renders edit mode with optional parent selector and emits parent updates', async () => {
    wrapper = mount(TagInlineForm, {
      props: {
        modelValue: 'MLRPE ds',
        mode: 'edit',
        placeholder: 'Tag name',
        ariaLabel: 'Edit tag',
        contextIcon: 'edit',
        contextValue: 'Work / MLRPE ds',
        showParentSelect: true,
        parentId: 1,
        parentOptions: [
          { id: 1, label: 'Work' },
          { id: 2, label: 'Personal' },
        ],
      },
    });

    expect(wrapper.find('.tag-inline-form__context').attributes('title')).toBe('Edit: Work / MLRPE ds');
    expect(wrapper.find('button[type="submit"]').attributes('aria-label')).toBe('Save');

    const select = wrapper.find<HTMLSelectElement>('select');
    expect(select.element.value).toBe('1');
    expect(select.findAll('option').map((opt) => opt.text())).toEqual(['None (root)', 'Work', 'Personal']);

    await select.setValue('2');
    expect(wrapper.emitted('update:parentId')?.[0]).toEqual([2]);

    await select.setValue('');
    expect(wrapper.emitted('update:parentId')?.[1]).toEqual(['']);

    setPreferredLocale('ru');
    await wrapper.vm.$nextTick();
    expect(wrapper.find('.tag-inline-form__context').attributes('title')).toBe('Изменить: Work / MLRPE ds');
    expect(wrapper.find('button[type="submit"]').attributes('aria-label')).toBe('Сохранить');
    expect(select.findAll('option')[0]?.text()).toBe('Нет (корневой)');
  });
});

describe('KnowledgeTagsManagerPanel inline tag creation and editing', () => {
  it('supports inline root creation, child creation, and inline editing with parent reassignment', async () => {
    apiMocks.jsonApiList.mockResolvedValue({
      data: [
        {
          id: '10',
          type: 'knowledge-tags',
          attributes: { name: 'MLRPE ds', full_name: 'MLRPE ds', parent_id: null },
        },
        {
          id: '11',
          type: 'knowledge-tags',
          attributes: { name: 'Child', full_name: 'MLRPE ds / Child', parent_id: 10 },
        },
        {
          id: '20',
          type: 'knowledge-tags',
          attributes: { name: 'Archive', full_name: 'Archive', parent_id: null },
        },
      ],
    });
    apiMocks.jsonApiCreate.mockResolvedValue({ data: { id: '30', type: 'knowledge-tags' } });
    apiMocks.jsonApiUpdate.mockResolvedValue({ data: { id: '10', type: 'knowledge-tags' } });

    const client = createTestQueryClient();
    wrapper = mount(KnowledgeTagsManagerPanel, {
      global: {
        plugins: [[VueQueryPlugin, { queryClient: client }]],
      },
    });
    await flushPromises();

    const addButton = wrapper.find<HTMLButtonElement>('button[aria-label="Add root tag"]');
    expect(addButton.classes()).not.toContain('active');

    await addButton.trigger('click');
    expect(addButton.classes()).toContain('active');
    expect(wrapper.find('.tag-inline-form').exists()).toBe(true);
    expect(wrapper.find('.tag-inline-form__context').exists()).toBe(false);
    expect(wrapper.find('.tag-inline-form__select').exists()).toBe(false);

    // Clicking + again while empty closes the inline editor.
    await addButton.trigger('click');
    expect(wrapper.find('.tag-inline-form').exists()).toBe(false);

    // Create a root tag.
    await addButton.trigger('click');
    await wrapper.find('.tag-inline-form__input').setValue('Research');
    await wrapper.find('.tag-inline-form').trigger('submit');
    await flushPromises();

    expect(apiMocks.jsonApiCreate).toHaveBeenCalledWith('/api/ash/knowledge-tags', 'knowledge-tags', {
      name: 'Research',
      parent_id: null,
    });
    expect(wrapper.find('.tag-inline-form').exists()).toBe(false);

    // Open child creation via the tree action menu for tag #10 (sorted second after Archive).
    const actionButtons = wrapper.findAll('button[aria-label="Tag actions"]');
    await actionButtons[1]!.trigger('click');
    const addChildItem = Array.from(document.querySelectorAll<HTMLButtonElement>('.floating-dropdown .menu-item')).find(
      (item) => item.textContent?.trim() === 'Add child'
    );
    expect(addChildItem).toBeDefined();
    addChildItem!.click();
    await wrapper.vm.$nextTick();

    expect(addButton.classes()).not.toContain('active');
    expect(wrapper.find('.tag-inline-form__context').attributes('title')).toBe('Parent: MLRPE ds');
    expect(wrapper.find('.tag-inline-form__select').exists()).toBe(false);
    await wrapper.find('.tag-inline-form__input').setValue('Metrics');
    await wrapper.find('.tag-inline-form').trigger('submit');
    await flushPromises();

    expect(apiMocks.jsonApiCreate).toHaveBeenCalledWith('/api/ash/knowledge-tags', 'knowledge-tags', {
      name: 'Metrics',
      parent_id: 10,
    });
    expect(wrapper.find('.tag-inline-form').exists()).toBe(false);

    // Open inline edit for tag #10: parent select excludes self (#10) and descendant (#11), keeping only #20.
    await actionButtons[1]!.trigger('click');
    const editItem = Array.from(document.querySelectorAll<HTMLButtonElement>('.floating-dropdown .menu-item')).find(
      (item) => item.textContent?.trim() === 'Edit'
    );
    expect(editItem).toBeDefined();
    editItem!.click();
    await wrapper.vm.$nextTick();

    expect(document.querySelector('[role="dialog"]')).toBeNull();
    expect(wrapper.find('.tag-inline-form').exists()).toBe(true);
    expect(wrapper.find('.tag-inline-form__context').attributes('title')).toBe('Edit: MLRPE ds');
    expect((wrapper.find<HTMLInputElement>('.tag-inline-form__input').element).value).toBe('MLRPE ds');

    const parentSelect = wrapper.find<HTMLSelectElement>('.tag-inline-form__select');
    expect(parentSelect.findAll('option').map((opt) => opt.text())).toEqual(['None (root)', 'Archive']);

    await wrapper.find('.tag-inline-form__input').setValue('MLRPE v2');
    await parentSelect.setValue('20');
    await wrapper.find('.tag-inline-form').trigger('submit');
    await flushPromises();

    expect(apiMocks.jsonApiUpdate).toHaveBeenCalledWith('/api/ash/knowledge-tags', 'knowledge-tags', 10, {
      name: 'MLRPE v2',
      parent_id: 20,
    });
    expect(wrapper.find('.tag-inline-form').exists()).toBe(false);
  });
});

describe('LlmConfigurationTagsManagerPanel inline tag creation and editing', () => {
  it('supports inline creation and inline editing without modals', async () => {
    apiMocks.jsonApiList.mockResolvedValue({
      data: [{ id: '5', type: 'llm-configuration-tags', attributes: { name: 'Fast' } }],
    });
    apiMocks.jsonApiCreate.mockResolvedValue({ data: { id: '6', type: 'llm-configuration-tags' } });
    apiMocks.jsonApiUpdate.mockResolvedValue({ data: { id: '5', type: 'llm-configuration-tags' } });

    const client = createTestQueryClient();
    wrapper = mount(LlmConfigurationTagsManagerPanel, {
      props: {
        collapsible: true,
        expanded: false,
      },
      global: {
        plugins: [[VueQueryPlugin, { queryClient: client }]],
      },
    });
    await flushPromises();

    const addButton = wrapper.find<HTMLButtonElement>('button[aria-label="Add tag"]');
    await addButton.trigger('click');

    expect(wrapper.emitted('update:expanded')).toEqual([[true]]);
    await wrapper.setProps({ expanded: true });

    expect(addButton.classes()).toContain('active');
    expect(wrapper.find('.tag-inline-form').exists()).toBe(true);

    await wrapper.find('.tag-inline-form__input').setValue('Cheap');
    await wrapper.find('.tag-inline-form').trigger('submit');
    await flushPromises();

    expect(apiMocks.jsonApiCreate).toHaveBeenCalledWith('/api/ash/llm-configuration-tags', 'llm-configuration-tags', {
      name: 'Cheap',
    });
    expect(wrapper.find('.tag-inline-form').exists()).toBe(false);

    // Open inline edit via tag actions menu.
    await wrapper.find('button[aria-label="Tag actions"]').trigger('click');
    const editItem = Array.from(document.querySelectorAll<HTMLButtonElement>('.floating-dropdown .menu-item')).find(
      (item) => item.textContent?.trim() === 'Edit'
    );
    expect(editItem).toBeDefined();
    editItem!.click();
    await wrapper.vm.$nextTick();

    expect(document.querySelector('[role="dialog"]')).toBeNull();
    expect(addButton.classes()).not.toContain('active');
    expect(wrapper.find('.tag-inline-form__context').attributes('title')).toBe('Edit: Fast');
    expect(wrapper.find('.tag-inline-form__select').exists()).toBe(false);

    await wrapper.find('.tag-inline-form__input').setValue('Ultra Fast');
    await wrapper.find('.tag-inline-form').trigger('submit');
    await flushPromises();

    expect(apiMocks.jsonApiUpdate).toHaveBeenCalledWith('/api/ash/llm-configuration-tags', 'llm-configuration-tags', 5, {
      name: 'Ultra Fast',
    });
    expect(wrapper.find('.tag-inline-form').exists()).toBe(false);

    // Open and dismiss with the cancel icon button.
    await addButton.trigger('click');
    expect(wrapper.find('.tag-inline-form').exists()).toBe(true);
    await wrapper.find('button[aria-label="Cancel"]').trigger('click');
    expect(wrapper.find('.tag-inline-form').exists()).toBe(false);
  });
});
