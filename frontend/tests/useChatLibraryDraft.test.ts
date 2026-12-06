import { computed, ref } from 'vue';
import { mount } from '@vue/test-utils';
import ChatLibrarySidebar from '@/features/chat/components/ChatLibrarySidebar.vue';
import { setPreferredLocale } from '@/i18n';
import { HttpError } from '@/api/client';
import type { ChatBindingKind, ChatBindingOption } from '@/features/chat/types';
import type { ChatKnowledgeBlock, ChatToolBinding } from '@/types/api';

const mocks = vi.hoisted(() => ({ updateChatRecord: vi.fn() }));

vi.mock('@/features/chat/chatAshApi', () => ({ updateChatRecord: mocks.updateChatRecord }));
vi.mock('@/features/stack/useStackNavigation', () => ({ useStackNavigation: () => ({}) }));

import { useChatLibraryDraft } from '@/features/chat/model/useChatLibraryDraft';

const block = (id: number, blockId: number, sequence = 0): ChatKnowledgeBlock => ({
  id, chat_id: 1, knowledge_block_id: blockId, enabled: true, sequence,
});
const tool: ChatToolBinding = {
  id: 10, chat_id: 1, tool_instance_id: 20, alias: 'search', enabled: true, sequence: 0,
};

const option = (kind: ChatBindingKind, binding_id: number, base: boolean, override: boolean | null = null): ChatBindingOption => ({
  kind, binding_id, target: kind.endsWith('_tool') ? { id: binding_id + 40, type: 'outlet', outlet_online: true } : { id: binding_id + 30 }, base_enabled: base, override_enabled: override, effective_enabled: override ?? base,
  name: `Binding ${binding_id}`, alias: null, sequence: 0, shadowed: false,
});

function createDraft(readonly = false) {
  const reloadChat = vi.fn().mockResolvedValue(undefined);
  const draft = useChatLibraryDraft({
    chatId: computed(() => 1),
    readOnly: computed(() => readonly),
    knowledgeBlocks: ref([]),
    toolLibrary: ref([]),
    stackOpen: vi.fn(),
    reloadChat,
  });
  draft.hydrate({ chatBlocks: [block(1, 11), block(2, 12, 1)], chatToolBindings: [tool] });
  return { draft, reloadChat };
}

describe('chat library refreshes', () => {
  beforeEach(() => {
    mocks.updateChatRecord.mockReset().mockResolvedValue(undefined);
  });

  it('preserves additions, removals, order and toggles during a refresh, then cancels to the latest server state', () => {
    const { draft } = createDraft();
    draft.addChatBlocks([42]);
    draft.removeChatBlock(1);
    draft.moveChatBlock(draft.chatBlocks.value[1], -1);
    draft.setChatBlockEnabled(2, false);
    draft.setChatToolBindingEnabled(10, false);
    const editedBlocks = [...draft.chatBlocks.value];

    draft.hydrate({ chatBlocks: [block(1, 11), block(3, 13, 1)], chatToolBindings: [tool] }, { preserveDraft: true });

    expect(draft.chatBlocks.value).toEqual(editedBlocks);
    expect(draft.chatToolBindings.value[0].enabled).toBe(false);
    expect(draft.chatTabDirty.value).toBe(true);
    draft.cancelChatChanges();
    expect(draft.linkedChatBlockIds.value).toEqual([11, 13]);
    expect(draft.chatToolBindings.value[0].enabled).toBe(true);
    expect(draft.chatTabDirty.value).toBe(false);
  });

  it('refreshes a clean list and resets dirty drafts when loading another chat', () => {
    const { draft } = createDraft();
    draft.hydrate({ chatBlocks: [block(3, 13)], chatToolBindings: [] }, { preserveDraft: true });
    expect(draft.linkedChatBlockIds.value).toEqual([13]);
    draft.addChatBlocks([42]);
    draft.hydrate({ chatBlocks: [], chatToolBindings: [] });
    expect(draft.linkedChatBlockIds.value).toEqual([]);
    expect(draft.chatTabDirty.value).toBe(false);
  });

  it('marks saved bindings clean and accepts their persistent IDs from the server', async () => {
    const { draft, reloadChat } = createDraft();
    draft.addChatBlocks([42]);
    reloadChat.mockImplementation(async () => {
      expect(draft.chatTabDirty.value).toBe(false);
      draft.hydrate({
        chatBlocks: [block(1, 11), block(2, 12, 1), block(3, 42, 2)],
        chatToolBindings: [tool],
      }, { preserveDraft: true });
    });

    await draft.saveChatChanges();

    expect(mocks.updateChatRecord).toHaveBeenCalledWith(1, {
      knowledge_block_bindings: [
        { id: 1, knowledge_block_id: 11, enabled: true },
        { id: 2, knowledge_block_id: 12, enabled: true },
        { knowledge_block_id: 42, enabled: true },
      ],
    });
    expect(draft.chatBlocks.value[2].id).toBe(3);
    expect(draft.chatTabDirty.value).toBe(false);
    expect(draft.savingChatChanges.value).toBe(false);
  });

  it('keeps edits made while the save is in flight dirty', async () => {
    let finishSave!: () => void;
    mocks.updateChatRecord.mockReturnValue(new Promise<void>((resolve) => { finishSave = resolve; }));
    const { draft } = createDraft();
    draft.addChatBlocks([42]);
    const saving = draft.saveChatChanges();
    draft.addChatBlocks([43]);
    finishSave();
    await saving;

    expect(draft.chatTabDirty.value).toBe(true);
    draft.cancelChatChanges();
    expect(draft.linkedChatBlockIds.value).toEqual([11, 12, 42]);
  });

  it('pins only edited rows by source and binding, even when their values match the bot', async () => {
    const { draft } = createDraft();
    draft.hydrate({ chatBlocks: [block(1, 11)], chatToolBindings: [tool], bindingOptions: [
      option('bot_tool', 7, false), option('personal_tool', 7, true), option('bot_block', 7, true),
    ] });
    draft.setBindingOverride({ kind: 'bot_tool', binding_id: 7, enabled: true });
    draft.setBindingOverride({ kind: 'bot_tool', binding_id: 7, enabled: false });
    draft.setBindingOverride({ kind: 'personal_tool', binding_id: 7, enabled: false });
    await draft.saveChatChanges();
    expect(mocks.updateChatRecord).toHaveBeenCalledWith(1, { binding_overrides: [
      { kind: 'bot_tool', binding_id: 7, enabled: false }, { kind: 'personal_tool', binding_id: 7, enabled: false },
    ] });
    expect(draft.chatTabDirty.value).toBe(false);
    draft.setBindingOverride({ kind: 'personal_tool', binding_id: 7, enabled: null });
    expect(draft.bindingOptions.value[1]).toMatchObject({ effective_enabled: true, override_enabled: null });
    await draft.saveChatChanges();
    expect(mocks.updateChatRecord).toHaveBeenLastCalledWith(1, {
      binding_overrides: [{ kind: 'personal_tool', binding_id: 7, enabled: null }],
    });
  });

  it('keeps only pending edits to surviving rows and accepts new defaults and untouched lists on refresh', async () => {
    const { draft } = createDraft();
    draft.hydrate({ chatBlocks: [block(1, 11)], chatToolBindings: [tool], bindingOptions: [
      option('personal_block', 1, false), option('bot_block', 2, true), option('bot_block', 3, true),
    ] });
    draft.setBindingOverride({ kind: 'bot_block', binding_id: 2, enabled: false });
    draft.setBindingOverride({ kind: 'personal_block', binding_id: 1, enabled: true });
    draft.hydrate({ chatBlocks: [block(4, 14)], chatToolBindings: [], bindingOptions: [
      option('personal_block', 1, true), option('bot_block', 3, false), option('bot_block', 5, true),
    ] }, { preserveDraft: true });
    expect(draft.bindingOptions.value.map((row) => [row.binding_id, row.override_enabled, row.effective_enabled])).toEqual([
      [1, true, true], [3, null, false], [5, null, true],
    ]);
    expect(draft.linkedChatBlockIds.value).toEqual([14]);
    expect(draft.chatToolBindings.value).toEqual([]);
    await draft.saveChatChanges();
    expect(mocks.updateChatRecord).toHaveBeenCalledWith(1, {
      binding_overrides: [{ kind: 'personal_block', binding_id: 1, enabled: true }],
    });
  });

  it('reloads available targets on an invalid overlay write, preserving other edits', async () => {
    const { draft, reloadChat } = createDraft();
    const keep = option('bot_block', 1, false);
    const removed = option('personal_block', 2, true);
    draft.hydrate({ chatBlocks: [], chatToolBindings: [], bindingOptions: [keep, removed] });
    draft.setBindingOverride({ kind: keep.kind, binding_id: keep.binding_id, enabled: true });
    draft.setBindingOverride({ kind: removed.kind, binding_id: removed.binding_id, enabled: false });
    mocks.updateChatRecord.mockRejectedValue(new HttpError({ status: 422, statusText: '', bodyText: '', bodyJson: null }));
    vi.spyOn(window, 'alert').mockImplementation(() => undefined);
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    reloadChat.mockImplementation(async () => {
      draft.hydrate({ chatBlocks: [], chatToolBindings: [], bindingOptions: [keep] }, { preserveDraft: true });
    });
    await draft.saveChatChanges();
    expect(reloadChat).toHaveBeenCalledOnce();
    expect(draft.bindingOptions.value).toEqual([{ ...keep, effective_enabled: true, override_enabled: true }]);
    expect(draft.chatTabDirty.value).toBe(true);
  });

  it('retains the later choice when accepting an in-flight overlay save', async () => {
    let finishSave!: () => void;
    mocks.updateChatRecord.mockReturnValue(new Promise<void>((resolve) => { finishSave = resolve; }));
    const { draft } = createDraft();
    draft.hydrate({ chatBlocks: [], chatToolBindings: [], bindingOptions: [option('bot_block', 9, false)] });
    draft.setBindingOverride({ kind: 'bot_block', binding_id: 9, enabled: true });
    const saving = draft.saveChatChanges();
    draft.setBindingOverride({ kind: 'bot_block', binding_id: 9, enabled: null });
    finishSave();
    await saving;
    expect(draft.chatTabDirty.value).toBe(true);
    expect(draft.bindingOptions.value[0].effective_enabled).toBe(false);
    draft.cancelChatChanges();
    expect(draft.bindingOptions.value[0]).toMatchObject({ effective_enabled: true, override_enabled: true });
  });

  it('does not change or save bindings in a read-only shared chat', async () => {
    const { draft } = createDraft(true);
    draft.hydrate({ chatBlocks: [], chatToolBindings: [], bindingOptions: [option('bot_tool', 4, false)] });
    draft.setBindingOverride({ kind: 'bot_tool', binding_id: 4, enabled: true });
    await draft.saveChatChanges();
    expect(draft.chatTabDirty.value).toBe(false);
    expect(mocks.updateChatRecord).not.toHaveBeenCalled();
  });

  it('retains the draft and original state when saving fails', async () => {
    mocks.updateChatRecord.mockRejectedValue(new Error('Save failed'));
    vi.spyOn(window, 'alert').mockImplementation(() => undefined);
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    const { draft, reloadChat } = createDraft();
    draft.addChatBlocks([42]);

    await draft.saveChatChanges();

    expect(draft.linkedChatBlockIds.value).toEqual([11, 12, 42]);
    expect(draft.chatTabDirty.value).toBe(true);
    expect(reloadChat).not.toHaveBeenCalled();
    draft.cancelChatChanges();
    expect(draft.linkedChatBlockIds.value).toEqual([11, 12]);
  });
});


describe('chat library binding controls', () => {
  afterEach(() => setPreferredLocale(null));

  function mountLibrary(bindingOptions: ChatBindingOption[], readonly = false) {
    const { draft } = createDraft();
    return mount(ChatLibrarySidebar, { props: {
      isMobile: false, chatTabDirty: true, savingChatChanges: false, readonly,
      chatBlocks: draft.chatBlocks.value, chatToolBindings: draft.chatToolBindings.value,
      toolLibrary: [], newChatToolInstanceIds: [], chatBlockName: draft.chatBlockName,
      chatBlockImage: draft.chatBlockImage, chatBlockVersion: () => '2',
      chatBlockTokenCount: () => 123, chatBlockMeta: draft.chatBlockMeta,
      toolLabel: draft.toolLabel, toolIsOutlet: draft.toolIsOutlet, toolIsOnline: draft.toolIsOnline,
      bindingOptions,
    }, global: { stubs: { ToolBindingPickerModal: true } } });
  }

  it('shows icon actions in the header for unsaved changes and disables them while saving', async () => {
    setPreferredLocale('ru');
    const wrapper = mountLibrary([]);
    const header = wrapper.get('.panel-header');
    const save = header.get('button[aria-label="Сохранить"]');
    const cancel = header.get('button[aria-label="Отмена"]');
    for (const button of [save, cancel]) {
      expect(button.text()).toBe('');
      expect(button.find('svg').exists()).toBe(true);
      expect(button.attributes('title')).toBe(button.attributes('aria-label'));
      await button.trigger('click');
    }
    expect(wrapper.emitted('save-chat-changes')).toHaveLength(1);
    expect(wrapper.emitted('cancel-chat-changes')).toHaveLength(1);

    await wrapper.setProps({ savingChatChanges: true });
    expect(header.get('button[aria-label="Сохранение…"]').attributes('disabled')).toBeDefined();
    expect(cancel.attributes('disabled')).toBeDefined();

    await wrapper.setProps({ savingChatChanges: false, chatTabDirty: false });
    expect(header.findAll('button')).toHaveLength(1);
    wrapper.unmount();
  });

  it('uses the same four ordered cards for inherited, personal and chat bindings', async () => {
    setPreferredLocale('ru');
    const wrapper = mountLibrary([
      { ...option('bot_block', 1, false), name: 'Bot guide', sequence: 10 },
      { ...option('personal_block', 1, false, true), name: 'My guide', target: { id: 32 } },
      { ...option('bot_tool', 1, true), alias: 'mail', shadowed: true },
      { ...option('personal_tool', 1, false, true), alias: 'mail', target: { id: 42, type: 'outlet', outlet_online: true } },
    ]);
    const sections = wrapper.findAll('.panel-section');
    expect(sections.map((section) => section.get('strong').text())).toEqual([
      'Блоки чата', 'Инструменты чата', 'Блоки бота', 'Инструменты бота',
    ]);
    const [chatBlocks, chatTools, botBlocks, botTools] = sections;
    const blocks = botBlocks.findAll('.kb-list-item');
    const tools = botTools.findAll('.tool-binding-list-item');
    expect(blocks.map((row) => row.get('.kb-list-item__title').text())).toEqual(['Bot guide', 'My guide']);
    expect(blocks[0].find('.kb-list-item__version').text()).toBe('v2');
    expect(blocks[0].find('.kb-list-item__tokens').text()).toContain('123');
    expect(botBlocks.text()).not.toContain('Как в боте');
    expect(botTools.text()).not.toContain('Как в боте');
    expect(blocks[1].get('.binding-origin').text()).toBe('Личное дополнение');
    for (const row of [blocks[0], tools[0]]) {
      expect(row.find('.binding-origin').exists()).toBe(false);
      expect(row.get('label').text()).toBe('');
    }
    for (const row of [blocks[1], tools[1]]) {
      expect(row.get('label').text()).toBe('*');
      expect(row.get('input').attributes('aria-description')).toBe('Отличается от моей настройки');
    }
    expect(tools[0].get('.tool-binding-list-item__shadowed').attributes('title')).toContain('алиасом имеет приоритет');
    expect(tools[1].find('.tool-type-badge').exists()).toBe(true);
    expect(tools[1].find('.status-dot.success').exists()).toBe(true);
    expect(chatBlocks.find('.kb-list-item').exists()).toBe(true);
    expect(chatTools.find('.tool-binding-list-item').exists()).toBe(true);
    for (const section of [botBlocks, botTools]) {
      expect(section.find('.list-header-action, [aria-label="Delete"], [aria-label="Move up"]').exists()).toBe(false);
    }
    for (const section of [chatBlocks, chatTools]) {
      expect(section.find('.list-header-action').exists()).toBe(true);
      expect(section.find('[aria-label="Delete"]').exists()).toBe(true);
    }

    await blocks[0].get('input').setValue(true);
    await blocks[1].get('button[aria-label="Вернуть как в моих настройках"]').trigger('click');
    await tools[1].get('button[aria-label="Вернуть как в моих настройках"]').trigger('click');
    expect(wrapper.emitted('set-binding-override')).toEqual([
      [{ kind: 'bot_block', binding_id: 1, enabled: true }],
      [{ kind: 'personal_block', binding_id: 1, enabled: null }],
      [{ kind: 'personal_tool', binding_id: 1, enabled: null }],
    ]);
    await blocks[0].get('a[href="/catalogs/knowledge-blocks/31"]').trigger('click');
    await tools[1].get('a[href="/catalogs/tools/42"]').trigger('click');
    expect(wrapper.emitted('open-chat-block-editor')).toEqual([[31, [31, 32]]]);
    expect(wrapper.emitted('open-chat-tool-editor')).toEqual([[42, [41, 42]]]);
    wrapper.unmount();
  });

  it('marks a bot checkbox only while its value differs from the default', async () => {
    setPreferredLocale('ru');
    const wrapper = mountLibrary([option('bot_block', 1, true, false), option('bot_tool', 2, false, true)]);
    const [, , blocks, tools] = wrapper.findAll('.panel-section');
    for (const section of [blocks, tools]) {
      expect(section.get('label').text()).toBe('*');
      expect(section.get('input').attributes('aria-description')).toBe('Отличается от настройки бота');
    }

    await wrapper.setProps({ bindingOptions: [option('bot_block', 1, true, true), option('bot_tool', 2, false)] });
    for (const section of [blocks, tools]) {
      expect(section.get('label').text()).toBe('');
      expect(section.get('input').attributes('aria-description')).toBeUndefined();
    }
    expect(blocks.find('button[aria-label="Вернуть как в боте"]').exists()).toBe(true);
    wrapper.unmount();
  });

  it('keeps empty sections and shows state without mutation controls in a shared chat', async () => {
    setPreferredLocale('ru');
    const wrapper = mountLibrary([option('bot_block', 1, false, true)], true);
    await wrapper.setProps({ chatBlocks: [], chatToolBindings: [] });
    const sections = wrapper.findAll('.panel-section');
    expect(sections).toHaveLength(4);
    const [chatBlocks, chatTools, botBlocks, botTools] = sections;
    expect(botBlocks.text()).toContain('Задано в этом чате · Включено');
    for (const section of [chatBlocks, chatTools, botTools]) {
      expect(section.find('.list .muted').exists()).toBe(true);
    }
    expect(wrapper.find('.panel-section input, .panel-section button').exists()).toBe(false);
    expect(wrapper.findAll('.panel-header button')).toHaveLength(1);
    wrapper.unmount();
  });
});
