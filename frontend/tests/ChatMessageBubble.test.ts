import { mount } from '@vue/test-utils';
import * as markdown from '@/utils/chatMarkdown';

import ChatMessageBubble from '@/components/chat/ChatMessageBubble.vue';
import { setPreferredLocale } from '@/i18n';
import type { ChatBranchMessage, ChatRelationSummary } from '@/types/api';

const messageWithItem = (
  id: number,
  role: 'user' | 'assistant',
  itemType: 'handoff_request' | 'handoff_summary' | 'input' | 'answer',
  text: string,
  status: ChatBranchMessage['status'] = 'done'
): ChatBranchMessage => ({
  id,
  role,
  status,
  content: {
    items: [
      {
        step_id: id * 10,
        step_sequence: 1,
        item_id: id * 100,
        item_sequence: 1,
        item_type: itemType,
      },
    ],
    parts: text
      ? [
          {
            content_id: id * 1000,
            sequence: 1,
            text,
            item_type: itemType,
            step_id: id * 10,
            step_sequence: 1,
            item_id: id * 100,
            item_sequence: 1,
          },
        ]
      : [],
    media: [],
  },
});

describe('ChatMessageBubble fork timeline', () => {
  it.each(['', 'Use this file'])('renders steering attachments with their instruction: %s', (text) => {
    const item = { step_id: 1, step_sequence: 1, item_id: 2, item_sequence: 1, item_type: 'steering' };
    const media = { ...item, id: 3, sequence: 2, kind: 'media',
      media: { external_id: 'file-3', filename: 'direction.txt', mime_type: 'text/plain', size_bytes: 5, sha256: '', is_image: false } };
    const message: ChatBranchMessage = { id: 1, role: 'assistant', status: 'done', content: {
      items: [item], parts: text ? [{ ...item, content_id: 4, sequence: 1, text }] : [], media: [media],
    } };
    const wrapper = mount(ChatMessageBubble, { props: { message, index: 0 }, global: { stubs: { RouterLink: true } } });
    expect(wrapper.get('.message-steering-part').text()).toContain('direction.txt');
    expect(wrapper.get('.message-steering-part').text()).toContain(text);
    if (!text) expect(wrapper.get('.message-steering-part').text()).not.toContain('…');
    expect(wrapper.findAll('.chat-media-item')).toHaveLength(1);
    expect(wrapper.find('.message-expanded-body > .chat-media-list').exists()).toBe(false);
  });

  it('hides provider annotations before rendering assistant Markdown, including during streaming', async () => {
    const start = '**First**\uE200cite\uE202turn259287search13';
    const wrapper = mount(ChatMessageBubble, {
      props: { message: messageWithItem(10, 'assistant', 'answer', start, 'generating'), index: 0 },
    });
    expect(wrapper.get('.message-content p').text()).toBe('First');

    const text = `${start}\uE202turn2view1\uE201 and \uE200[hidden](https://example.org)\n\uE201**last**`;
    const message = messageWithItem(10, 'assistant', 'answer', text);
    await wrapper.setProps({ message });
    expect(wrapper.get('.message-content').text()).toBe('First and last');
    expect(wrapper.findAll('.message-content strong').map((el) => el.text())).toEqual(['First', 'last']);
    expect(wrapper.find('.message-content a').exists()).toBe(false);
    expect(message.content?.parts[0]?.text).toBe(text);
    wrapper.unmount();
  });

  it('keeps literal markers in user input and unmatched delimiters in completed answers', async () => {
    const text = 'Example: \uE200cite\uE202turn1view2\uE201';
    const wrapper = mount(ChatMessageBubble, {
      props: { message: messageWithItem(10, 'user', 'input', text), index: 0 },
    });
    expect(wrapper.get('.message-content').text()).toBe(text);

    const unmatched = 'Keep \uE200the rest of the answer';
    await wrapper.setProps({ message: messageWithItem(11, 'assistant', 'answer', unmatched) });
    expect(wrapper.get('.message-content').text()).toBe(unmatched);
    await wrapper.setProps({ message: messageWithItem(11, 'assistant', 'answer', '\uE200cite\uE202turn1view2\uE201') });
    expect(wrapper.find('.message-answer-part').exists()).toBe(false);
    wrapper.unmount();
  });

  it('resolves attachment links as streamed Markdown becomes complete', async () => {
    const fileId = 'c6012361-90b8-4f6b-afb0-35729ae584c6';
    const message = (text: string): ChatBranchMessage => ({
      id: 10,
      role: 'assistant',
      status: 'generating',
      content: { items: [], parts: [{ content_id: 1, sequence: 1, text, item_type: 'answer' }], media: [] },
    });
    const wrapper = mount(ChatMessageBubble, {
      props: { message: message('[Download](file://c6012361'), index: 0 },
    });

    expect(wrapper.find('.message-content a[href]').exists()).toBe(false);
    await wrapper.setProps({
      message: message(`[Download](file://${fileId})\n\n![Signature](file://${fileId})`),
    });
    expect(wrapper.get('.message-content a').attributes('href')).toBe(`/api/bff/chat-files/${fileId}`);
    expect(wrapper.get('.message-content a').attributes()).toHaveProperty('download');
    expect(wrapper.get('.message-content img').attributes('src')).toBe(`/api/bff/chat-files/${fileId}?inline=1`);
    const click = new MouseEvent('click', { bubbles: true, cancelable: true });
    wrapper.get('.message-content a').element.dispatchEvent(click);
    expect(click.defaultPrevented).toBe(true);
    expect(wrapper.emitted('attachment-open')).toEqual([[{ messageId: 10, fileId, contents: [] }]]);
    wrapper.unmount();
  });

  it('embeds images through one MiB and opens larger images only on click', async () => {
    setPreferredLocale('ru');
    const smallId = 'c6012361-90b8-4f6b-afb0-35729ae584c6';
    const largeId = '297cb6da-fb30-4c54-8110-b8352e6ea639';
    const media = [smallId, largeId].map((id, index) => ({
      id: index + 2, sequence: index + 1, kind: 'media', item_type: 'artifact',
      media: {
        external_id: `content-${index}`, file_external_id: id, filename: 'map.png', mime_type: 'image/png',
        size_bytes: 1024 * 1024 + index, width: 480, height: 540, sha256: '', is_image: true,
      },
    }));
    const message: ChatBranchMessage = {
      id: 10, role: 'assistant', status: 'done',
      content: { items: [], media, parts: [{
        content_id: 1, sequence: 1, item_type: 'answer',
        text: `![Small](file://${smallId})\n\n![Карта](file://${largeId.toUpperCase()} "Original")`,
      }] },
    };
    const wrapper = mount(ChatMessageBubble, { props: { message, index: 0 } });
    const body = wrapper.get('.message-content');
    expect(body.findAll('img')).toHaveLength(1);
    expect(body.get('img').attributes('src')).toBe(`/api/bff/chat-files/${smallId}?inline=1`);
    expect(body.get('img').attributes()).toMatchObject({ width: '480', height: '540', loading: 'lazy' });
    expect(body.get('img').classes()).not.toContain('chat-image-pending');
    const link = body.get('a');
    expect(link.text()).toBe('Открыть изображение «Карта»');
    expect(link.attributes('href')).toBe(`/api/bff/chat-files/${largeId}`);
    expect(link.attributes('title')).toBe('Original');
    await link.trigger('click');
    expect(wrapper.emitted('attachment-open')).toEqual([[{ messageId: 10, fileId: largeId, contents: media }]]);
    wrapper.unmount();
  });

  it('turns an unavailable inline image from another message into a preview link', async () => {
    const fileId = 'c6012361-90b8-4f6b-afb0-35729ae584c6';
    const message = messageWithItem(10, 'user', 'input', `![](file://${fileId}) ![Web](https://example.com/image.jpg)`);
    const wrapper = mount(ChatMessageBubble, { props: { message, index: 0 } });
    const body = wrapper.get('.message-content');
    for (const image of body.findAll('img')) image.element.dispatchEvent(new Event('error'));
    expect(body.findAll('img')).toHaveLength(1);
    expect(body.get('img').attributes('alt')).toBe('Web');
    expect(body.get('a').text()).toBe('View image');
    await body.get('a').trigger('click');
    expect(wrapper.emitted('attachment-open')).toEqual([[{ messageId: 10, fileId, contents: [] }]]);
    wrapper.unmount();
  });

  it('keeps external links and modified attachment clicks native', async () => {
    const fileId = 'c6012361-90b8-4f6b-afb0-35729ae584c6';
    const wrapper = mount(ChatMessageBubble, {
      props: {
        message: {
          id: 10, role: 'user', status: 'done',
          content: { items: [], media: [], parts: [{
            content_id: 1, sequence: 1, item_type: 'input',
            text: `[File](file://${fileId})\n\n[Web](https://example.com)`,
          }] },
        },
        index: 0,
      },
    });

    await wrapper.get('.message-content a[href^="https:"]').trigger('click');
    for (const modifier of ['ctrlKey', 'metaKey', 'shiftKey', 'altKey']) {
      await wrapper.get('.message-content a[download]').trigger('click', { [modifier]: true });
    }
    expect(wrapper.emitted('attachment-open')).toBeUndefined();
    wrapper.unmount();
  });

  beforeEach(() => {
    setPreferredLocale('en');
  });

  afterEach(() => {
    vi.restoreAllMocks();
    setPreferredLocale(null);
    document.body.innerHTML = '';
  });

  it('shows combined subchat cost and falls back to the message-only total', async () => {
    const wrapper = mount(ChatMessageBubble, {
      props: {
        message: {
          id: 10,
          role: 'assistant',
          status: 'done',
          usage: {
            total_cost: 0.01,
            subchat_cost: 0.02,
            combined_total_cost: 0.03,
          },
        },
        index: 0,
      },
    });

    expect(wrapper.get('.message-meta').text()).toContain('$0.03');

    await wrapper.setProps({
      message: {
        id: 10,
        role: 'assistant',
        status: 'done',
        usage: { total_cost: 0.004 },
      },
    });

    expect(wrapper.get('.message-meta').text()).toContain('$0.004');
  });

  it('renders a fork between answer items at the originating tool call position', () => {
    const message: ChatBranchMessage = {
      id: 10,
      role: 'assistant',
      status: 'done',
      content: {
        items: [],
        parts: [
          {
            content_id: 2,
            sequence: 1,
            text: 'After the fork',
            item_type: 'answer',
            step_sequence: 1,
            item_sequence: 3,
          },
          {
            content_id: 1,
            sequence: 1,
            text: 'Before the fork',
            item_type: 'answer',
            step_sequence: 1,
            item_sequence: 1,
            created_at: '2026-07-23T10:15:00Z',
          },
        ],
        media: [],
      },
    };

    const fork: ChatRelationSummary = {
      chat_id: 20,
      kind: 'fork',
      note: 'Investigate independently',
      parent_tool_call_item_id: 30,
      anchor_message_id: 10,
      anchor_tool_call_item_id: 30,
      anchor_step_sequence: 1,
      anchor_item_sequence: 2,
      created_at: '2026-07-23T10:16:00Z',
    };

    const wrapper = mount(ChatMessageBubble, {
      props: {
        message,
        index: 0,
        forkRelations: [fork],
      },
      global: {
        stubs: {
          RouterLink: {
            template: '<a><slot /></a>',
          },
        },
      },
    });

    const entries = wrapper.get('.message-content').findAll(
      ':scope > .message-answer-part, :scope > .message-fork-entry'
    );

    expect(entries).toHaveLength(3);
    expect(entries[0]?.text()).toContain('Before the fork');
    expect(entries[0]?.get('.message-answer-time').text()).toMatch(/^\d{2}:\d{2} · 1$/);
    expect(entries[1]?.get('.message-fork-card').text()).toContain('Investigate independently');
    expect(
      entries[1]?.get(':scope > .message-fork-card + .message-fork-entry__meta').text()
    ).toMatch(/^\d{2}:\d{2} · 1$/);
    expect(entries[1]?.get('.message-fork-card').find('.message-fork-entry__meta').exists()).toBe(false);
    expect(entries[2]?.text()).toContain('After the fork');

    wrapper.unmount();
  });

  it('renders a parent fork link at the mirrored tool call position', () => {
    const message: ChatBranchMessage = {
      id: 10,
      role: 'assistant',
      status: 'done',
      content: {
        items: [],
        parts: [
          {
            content_id: 2,
            sequence: 1,
            text: 'Child answer',
            item_type: 'answer',
            step_sequence: 2,
            item_sequence: 1,
          },
          {
            content_id: 1,
            sequence: 1,
            text: 'Copied context',
            item_type: 'answer',
            step_sequence: 1,
            item_sequence: 1,
          },
        ],
        media: [],
      },
    };

    const parentFork: ChatRelationSummary = {
      chat_id: 5,
      kind: 'fork',
      note: 'Parent chat',
      background_task: true,
      parent_tool_call_item_id: 30,
      anchor_message_id: 10,
      anchor_tool_call_item_id: 40,
      anchor_step_sequence: 1,
      anchor_item_sequence: 2,
    };

    const wrapper = mount(ChatMessageBubble, {
      props: {
        message,
        index: 0,
        parentForkRelation: parentFork,
      },
      global: {
        stubs: {
          RouterLink: {
            template: '<a><slot /></a>',
          },
        },
      },
    });

    const entries = wrapper.get('.message-content').findAll(
      ':scope > .message-answer-part, :scope > .message-fork-entry'
    );

    expect(entries).toHaveLength(3);
    expect(entries[0]?.text()).toContain('Copied context');
    expect(entries[1]?.get('.message-fork-card').classes()).toContain('message-fork-card--parent');
    expect(entries[1]?.text()).toContain('Fork of');
    expect(entries[1]?.text()).toContain('Parent chat');
    expect(entries[1]?.find('.chat-relation-indicators__background-task').exists()).toBe(false);
    expect(entries[2]?.text()).toContain('Child answer');
  });

  it('uses spawn labels and identifies each tool for positioned spawn relations', async () => {
    const message: ChatBranchMessage = {
      id: 10,
      role: 'assistant',
      status: 'done',
      content: { items: [], parts: [], media: [] },
    };

    const spawn: ChatRelationSummary = {
      chat_id: 6,
      kind: 'spawn',
      note: 'Fresh subchat',
      parent_tool_name: 'Code reviewer',
      background_task: true,
      last_message_status: 'canceled',
      anchor_message_id: 10,
      anchor_tool_call_item_id: 41,
      anchor_step_sequence: 1,
      anchor_item_sequence: 2,
    };

    const wrapper = mount(ChatMessageBubble, {
      props: {
        message,
        index: 0,
        forkRelations: [spawn, { ...spawn, chat_id: 7, parent_tool_name: 'Research assistant' }],
      },
      global: {
        stubs: {
          RouterLink: {
            template: '<a><slot /></a>',
          },
        },
      },
    });

    const relation = wrapper.get('.message-fork-card');
    expect(relation.text()).toContain('Spawned into');
    expect(relation.text()).toContain('Fresh subchat');
    expect(wrapper.findAll('.chat-relation-tool').map((label) => label.text())).toEqual([
      'via Code reviewer',
      'via Research assistant',
    ]);
    expect(relation.get('.chat-relation-tool').attributes('title')).toBe('Tool: Code reviewer');
    expect(relation.find('.chat-relation-indicators__background-task').exists()).toBe(true);
    expect(relation.get('.chat-generation-state').classes()).toContain(
      'chat-generation-state--canceled'
    );

    setPreferredLocale('ru');
    await wrapper.setProps({ forkRelations: [{ ...spawn, parent_tool_name: 'Code reviewer' }] });
    expect(wrapper.get('.chat-relation-tool').text()).toBe('через Code reviewer');
    expect(wrapper.get('.chat-relation-tool').attributes('title')).toBe('Инструмент: Code reviewer');

    await wrapper.setProps({ forkRelations: [{ ...spawn, parent_tool_name: null }] });
    expect(wrapper.find('.chat-relation-tool').exists()).toBe(false);
  });

  it('distinguishes copying the final answer from copying all answer items', async () => {
    setPreferredLocale('ru');
    const message: ChatBranchMessage = {
      id: 10,
      role: 'assistant',
      status: 'done',
      content: {
        items: [],
        parts: [],
        media: [],
      },
    };

    const wrapper = mount(ChatMessageBubble, {
      props: {
        message,
        index: 0,
        copied: true,
      },
    });

    expect(wrapper.get('.copy-hint').text()).toBe('Скопировано');

    await wrapper.setProps({ copiedAll: true });

    expect(wrapper.get('.copy-hint').text()).toBe('Скопировано всё');
  });

  it('renders request and summary as two independently collapsed system events', async () => {
    const request = mount(ChatMessageBubble, {
      props: { message: messageWithItem(20, 'user', 'handoff_request', 'Internal request'), index: 0 },
    });
    const summary = mount(ChatMessageBubble, {
      props: { message: messageWithItem(21, 'assistant', 'handoff_summary', 'Transfer summary'), index: 1 },
    });

    const requestToggle = request.get('.handoff-system-event__toggle');
    const summaryToggle = summary.get('.handoff-system-event__toggle');

    expect(requestToggle.text()).toContain('Context compaction requested');
    expect(summaryToggle.text()).toContain('Context summary prepared');
    expect(requestToggle.attributes('aria-expanded')).toBe('false');
    expect(summaryToggle.attributes('aria-expanded')).toBe('false');
    expect(request.find('.message-expanded-body').exists()).toBe(false);
    expect(summary.find('.message-expanded-body').exists()).toBe(false);

    await requestToggle.trigger('click');

    expect(requestToggle.attributes('aria-expanded')).toBe('true');
    expect(request.find('.message-expanded-body').exists()).toBe(true);
    expect(request.get('.message-content').text()).toContain('Internal request');
    expect(summaryToggle.attributes('aria-expanded')).toBe('false');
  });

  it.each([
    ['generating', 'Preparing context summary…'],
    ['error', 'Context compaction failed'],
    ['canceled', 'Context compaction canceled'],
  ] as const)('shows the %s summary status in the compact row', (status, label) => {
    const message = messageWithItem(22, 'assistant', 'handoff_summary', '', status);
    if (status === 'error') message.error_detail = 'Provider error';

    const wrapper = mount(ChatMessageBubble, {
      props: { message, index: 0 },
    });

    expect(wrapper.get('.handoff-system-event__toggle').text()).toContain(label);
    expect(wrapper.get('.handoff-system-event__toggle').attributes('aria-expanded')).toBe('false');
  });

  it('treats an empty expected assistant message as a pending handoff summary', () => {
    const message: ChatBranchMessage = {
      id: 23,
      role: 'assistant',
      status: 'generating',
      content: { items: [], parts: [], media: [] },
    };

    const wrapper = mount(ChatMessageBubble, {
      props: { message, index: 0, expectedHandoffEventKind: 'handoff_summary' },
    });

    expect(wrapper.get('.handoff-system-event__toggle').text()).toContain('Preparing context summary…');
  });

  it('renders plain context as an ordinary editable user message', () => {
    const wrapper = mount(ChatMessageBubble, {
      props: {
        message: messageWithItem(24, 'user', 'input', 'Continue from this context'),
        index: 0,
      },
    });

    expect(wrapper.find('.handoff-system-event__toggle').exists()).toBe(false);
    expect(wrapper.get('.message-content [data-i18n-ignore]').text()).toContain('Continue from this context');
    expect(wrapper.get('.message-actions').element.closest('[data-i18n-ignore]')).toBeNull();
    expect(wrapper.find('[aria-label="Branch from message 1"]').exists()).toBe(true);
  });

  it('defers Markdown and media until each localized handoff section is opened', async () => {
    const render = vi.spyOn(markdown, 'renderChatMessageHtml');
    setPreferredLocale('ru');

    const message: ChatBranchMessage = {
      id: 27,
      role: 'user',
      status: 'done',
      content: {
        items: [
          {
            step_id: 1,
            step_sequence: 1,
            item_id: 10,
            item_sequence: 1,
            item_type: 'handoff_history',
          },
          {
            step_id: 1,
            step_sequence: 1,
            item_id: 11,
            item_sequence: 2,
            item_type: 'handoff_message',
          },
        ],
        parts: [
          {
            content_id: 1,
            sequence: 1,
            text: 'Original request\uE200cite\uE202turn1search2\uE201',
            item_type: 'handoff_history',
            step_id: 1,
            step_sequence: 1,
            item_id: 10,
            item_sequence: 1,
            handoff_entry: {
              entry_kind: 'message',
              role: 'assistant',
              created_at: '2026-07-22T10:30:00Z',
              omitted_count: null,
            },
          },
          {
            content_id: 2,
            sequence: 2,
            text: 'Archived context note',
            item_type: 'handoff_history',
            step_id: 1,
            step_sequence: 1,
            item_id: 10,
            item_sequence: 1,
            handoff_entry: {
              entry_kind: null,
              role: null,
              created_at: '2026-07-22T10:31:00Z',
              omitted_count: null,
            },
          },
          {
            content_id: 3,
            sequence: 1,
            text: 'Transfer summary',
            item_type: 'handoff_message',
            step_id: 1,
            step_sequence: 1,
            item_id: 11,
            item_sequence: 2,
          },
        ],
        media: [
          {
            id: 4,
            step_id: 1,
            step_sequence: 1,
            item_id: 10,
            item_sequence: 1,
            item_type: 'handoff_history',
            external_id: 'content-4',
            sequence: 3,
            kind: 'media',
            media: {
              external_id: 'file-4',
              filename: 'full_conversation.md',
              mime_type: 'text/markdown',
              size_bytes: 128,
              sha256: 'sha256',
              is_image: false,
            },
          },
        ],
      },
    };

    const wrapper = mount(ChatMessageBubble, { props: { message, index: 0 } });
    const sections = wrapper.findAll('.handoff-context__section');

    expect(sections).toHaveLength(2);
    expect(sections[0]?.get('summary').text()).toBe('История');
    expect(sections[1]?.get('summary').text()).toBe('Сводка контекста');
    expect(sections[0]?.attributes('open')).toBeUndefined();
    expect(sections[1]?.attributes('open')).toBeUndefined();
    expect(render).not.toHaveBeenCalled();
    expect(wrapper.find('.handoff-context__body').exists()).toBe(false);
    expect(wrapper.find('.message-answer-part').exists()).toBe(false);

    await sections[0]!.get('summary').trigger('click');
    await sections[0]!.trigger('toggle');
    expect(sections[0]!.attributes('open')).toBe('');
    expect(sections[0]!.text()).toContain('Ассистент');
    expect(sections[0]!.get('[data-i18n-ignore]').text()).toBe('Original request');
    expect(sections[0]!.text()).toContain('Archived context note');
    expect(sections[0]!.text()).toContain('full_conversation.md');
    expect(sections[1]!.text()).not.toContain('Transfer summary');
    expect(render).toHaveBeenCalledTimes(2);

    await sections[1]!.get('summary').trigger('click');
    await sections[1]!.trigger('toggle');
    expect(sections[1]!.get('[data-i18n-ignore]').text()).toContain('Transfer summary');
    expect(render).toHaveBeenCalledTimes(3);
    wrapper.unmount();
  });

  it('keeps assistant checkpoints at their timeline positions with lazy text and inline archives', async () => {
    const rows: Array<[number, number, string, string]> = [
      [1, 1, 'answer', 'Before compaction'],
      [1, 2, 'handoff_history', 'First history preview...'],
      [1, 3, 'handoff_message', 'First summary'],
      [2, 1, 'answer', 'Between compactions'],
      [2, 2, 'handoff_history', 'Second history'],
      [2, 3, 'handoff_message', 'Second summary'],
      [3, 1, 'answer', 'After compaction'],
    ];
    const items = rows.map(([step, sequence, type]) => ({
      step_id: step * 10, step_sequence: step, item_id: step * 100 + sequence,
      item_sequence: sequence, item_type: type,
    }));
    const archive = (itemIndex: number, id: number, filename: string) => ({
      ...items[itemIndex], id, sequence: 2, kind: 'media',
      media: { external_id: `file-${id}`, filename, mime_type: 'text/markdown', size_bytes: 128, sha256: '', is_image: false },
    });
    const historyArchive = archive(1, 801, 'first-history.md');
    const summaryArchive = archive(5, 802, 'second-summary.md');
    const ordinaryAttachment = { ...archive(6, 803, 'report.md'), item_type: 'artifact' };
    const message: ChatBranchMessage = {
      id: 28, role: 'assistant', status: 'done', content: {
        items: [...items].reverse(),
        parts: rows.map((row, index) => ({
          ...items[index], content_id: index + 1, sequence: 1, text: row[3],
          content_text_truncated: index === 1,
        })).reverse(),
        media: [historyArchive, summaryArchive, ordinaryAttachment],
      },
    };
    const wrapper = mount(ChatMessageBubble, { props: { message, index: 0 } });
    const checkpoints = wrapper.findAll('.handoff-context');
    const timeline = wrapper.findAll('.message-content > .message-answer-part, .message-content > .handoff-context');

    expect(checkpoints).toHaveLength(2);
    expect(timeline).toHaveLength(5);
    expect(timeline.map((entry) => entry.text())).toEqual([
      expect.stringContaining('Before compaction'), expect.stringContaining('History'),
      expect.stringContaining('Between compactions'), expect.stringContaining('History'),
      expect.stringContaining('After compaction'),
    ]);
    expect(checkpoints.map((entry) => entry.attributes('data-step-sequence'))).toEqual(['1', '2']);
    expect(wrapper.findAll('.handoff-context__section')).toHaveLength(4);
    expect(wrapper.findAll('.handoff-context details[open]')).toHaveLength(0);
    expect(checkpoints[0]!.text()).not.toContain('Second history');
    expect(checkpoints[0]!.text()).not.toContain('First history');
    expect(checkpoints[1]!.text()).not.toContain('second-summary.md');
    expect(wrapper.get('.message-expanded-body > .chat-media-list').text()).toContain('report.md');
    expect(wrapper.get('.message-expanded-body > .chat-media-list').text()).not.toContain('history.md');
    expect(wrapper.get('.message-expanded-body > .chat-media-list').text()).not.toContain('summary.md');
    expect(wrapper.findAll('.chat-media-item')).toHaveLength(1);
    expect(wrapper.emitted('content-open')).toBeUndefined();

    await checkpoints[0]!.get('summary').trigger('click');
    await checkpoints[0]!.get('details').trigger('toggle');
    expect(checkpoints[0]!.text()).toContain('first-history.md');
    expect(checkpoints[0]!.get('details').attributes('open')).toBe('');
    expect(checkpoints[1]!.get('details').attributes('open')).toBeUndefined();
    expect(wrapper.emitted('content-open')).toBeUndefined();
    await checkpoints[0]!.get('.handoff-context__full-text').trigger('click');
    expect(wrapper.emitted('content-open')).toEqual([[{ messageId: 28, contentId: 2, title: 'History' }]]);
    await checkpoints[0]!.get('.chat-media-item').trigger('click');
    expect(wrapper.emitted('attachment-open')).toEqual([[{
      messageId: 28, content: historyArchive, contents: message.content!.media,
    }]]);
    wrapper.unmount();
  });

  it('omits empty history sections and blank entries of migrated legacy checkpoints', async () => {
    const item = (item_id: number, item_sequence: number, item_type: string) => ({
      step_id: 1, step_sequence: 1, item_id, item_sequence, item_type,
    });
    const message: ChatBranchMessage = {
      id: 30,
      role: 'user',
      status: 'done',
      content: {
        items: [item(10, 1, 'handoff_history'), item(11, 2, 'handoff_message')],
        parts: [
          {
            content_id: 1, sequence: 1, text: '<stripped as a tag>', ...item(10, 1, 'handoff_history'),
            handoff_entry: { entry_kind: 'message', role: 'assistant', created_at: null, omitted_count: null },
          },
          { content_id: 2, sequence: 1, text: 'Summary only', ...item(11, 2, 'handoff_message') },
        ],
        media: [],
      },
    };
    const wrapper = mount(ChatMessageBubble, { props: { index: 0, message } });
    expect(wrapper.findAll('.handoff-context').length).toBe(1);
    expect(wrapper.find('.handoff-context__history').exists()).toBe(false);
    await wrapper.get('.handoff-context__message summary').trigger('click');
    await wrapper.get('.handoff-context__message').trigger('toggle');
    expect(wrapper.get('.handoff-context__message').text()).toContain('Summary only');
    expect(wrapper.findAll('.handoff-context__entry').length).toBe(1);
    wrapper.unmount();
  });

  it('keeps media-only checkpoint items visible without adding bottom attachments', async () => {
    const wrapper = mount(ChatMessageBubble, { props: {
      index: 0,
      message: { id: 29, role: 'assistant', status: 'generating', content: {
        items: [], parts: [], media: [{
          id: 9, sequence: 1, kind: 'media', item_type: 'handoff_history', step_sequence: 2, item_sequence: 3,
          media: { external_id: 'file-9', filename: 'archive.md', mime_type: 'text/markdown', size_bytes: 42, sha256: '', is_image: false },
        }],
      } },
    } });
    expect(wrapper.get('.handoff-context__history').attributes('open')).toBeUndefined();
    await wrapper.get('.handoff-context__history summary').trigger('click');
    await wrapper.get('.handoff-context__history').trigger('toggle');
    expect(wrapper.get('.handoff-context__history').text()).toContain('archive.md');
    expect(wrapper.find('.message-expanded-body > .chat-media-list').exists()).toBe(false);
    wrapper.unmount();
  });

  it('groups handoff items inline inside mixed messages without changing ordinary items', async () => {
    const message: ChatBranchMessage = {
      id: 25,
      role: 'user',
      status: 'done',
      content: {
        items: [
          {
            step_id: 1,
            step_sequence: 1,
            item_id: 10,
            item_sequence: 1,
            item_type: 'input',
          },
          {
            step_id: 1,
            step_sequence: 1,
            item_id: 11,
            item_sequence: 2,
            item_type: 'handoff_request',
          },
        ],
        parts: [
          {
            content_id: 1,
            sequence: 1,
            text: 'Ordinary content',
            item_type: 'input',
            step_id: 1,
            step_sequence: 1,
            item_id: 10,
            item_sequence: 1,
          },
          {
            content_id: 2,
            sequence: 1,
            text: 'Internal request',
            item_type: 'handoff_request',
            step_id: 1,
            step_sequence: 1,
            item_id: 11,
            item_sequence: 2,
          },
        ],
        media: [],
      },
    };

    const wrapper = mount(ChatMessageBubble, { props: { message, index: 0 } });

    expect(wrapper.find('.handoff-system-event__toggle').exists()).toBe(false);
    expect(wrapper.get('.message-answer-part').text()).toContain('Ordinary content');
    expect(wrapper.get('.handoff-inline-event').attributes('open')).toBeUndefined();
    expect(wrapper.get('.handoff-inline-event > summary').text()).toBe('Compaction request');
    expect(wrapper.find('.handoff-inline-event__content').exists()).toBe(false);
    await wrapper.get('.handoff-inline-event > summary').trigger('click');
    await wrapper.get('.handoff-inline-event').trigger('toggle');
    expect(wrapper.get('.handoff-inline-event__content').text()).toContain('Internal request');
  });

  it('offers message stats when only the subchats reported usage', async () => {
    const wrapper = mount(ChatMessageBubble, {
      attachTo: document.body,
      props: {
        message: {
          id: 27,
          role: 'assistant',
          status: 'done',
          usage: { total: {}, subchat_total: { input_tokens: 90, cost: 0.04 } },
        },
        index: 0,
      },
    });

    await wrapper.get('[aria-label="More actions for message 1"]').trigger('click');
    expect(document.body.querySelector('[aria-label="Show message stats for message 1"]')).not.toBeNull();

    wrapper.unmount();
  });

  it('keeps only read-only actions for messages containing handoff events', async () => {
    const message = messageWithItem(26, 'assistant', 'handoff_summary', 'Transfer summary', 'error');
    message.working = { step_count: 1, completed_step_duration_ms: 0 };
    message.usage = { total: { input_tokens: 10 } };

    const wrapper = mount(ChatMessageBubble, {
      attachTo: document.body,
      props: {
        message,
        index: 0,
        canDelete: true,
      },
    });

    await wrapper.get('.handoff-system-event__toggle').trigger('click');

    expect(wrapper.find('[aria-label="Copy message 1"]').exists()).toBe(true);
    expect(wrapper.find('[aria-label="Branch from message 1"]').exists()).toBe(false);
    expect(wrapper.find('.retry-link').exists()).toBe(false);

    await wrapper.get('[aria-label="More actions for message 1"]').trigger('click');

    const menuText = document.body.querySelector('.message-actions-menu')?.textContent || '';
    expect(menuText).toContain('Stats');
    expect(menuText).toContain('Bookmark');
    expect(menuText).not.toContain('Edit');
    expect(menuText).not.toContain('Branch to new chat');
    expect(menuText).not.toContain('Delete');

    wrapper.unmount();
  });
});

describe('ChatMessageBubble generation configuration', () => {
  const answer = (status: ChatBranchMessage['status']): ChatBranchMessage => ({
    id: 12,
    role: 'assistant',
    status,
    llm_configuration_id: 7,
    content: { items: [], parts: [{ content_id: 1, sequence: 1, text: 'Partial', item_type: 'answer' }], media: [] },
  });

  afterEach(() => {
    setPreferredLocale(null);
  });

  it('marks a generating answer that runs with a configuration other than the selected one', () => {
    setPreferredLocale('en');
    const wrapper = mount(ChatMessageBubble, {
      props: { message: answer('generating'), index: 0, generationConfigMismatchLabel: 'Model A' },
    });

    const note = wrapper.get('.generation-config-note');
    expect(note.text()).toBe('Generating with Model A');
    expect(note.attributes('title')).toBe(
      'Current response is being generated with Model A. The selected configuration applies to the next message.'
    );
    wrapper.unmount();
  });

  it('localizes the generation configuration note', () => {
    setPreferredLocale('ru');
    const wrapper = mount(ChatMessageBubble, {
      props: { message: answer('generating'), index: 0, generationConfigMismatchLabel: 'Model A' },
    });

    expect(wrapper.get('.generation-config-note').text()).toBe('Генерируется с Model A');
    wrapper.unmount();
  });

  it('omits the note without a mismatch or after the generation finishes', async () => {
    const wrapper = mount(ChatMessageBubble, {
      props: { message: answer('generating'), index: 0 },
    });
    expect(wrapper.find('.generation-config-note').exists()).toBe(false);

    await wrapper.setProps({ message: answer('done'), generationConfigMismatchLabel: 'Model A' });
    expect(wrapper.find('.generation-config-note').exists()).toBe(false);
    wrapper.unmount();
  });
});
