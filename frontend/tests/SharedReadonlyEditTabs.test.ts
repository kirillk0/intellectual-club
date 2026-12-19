import { flushPromises, shallowMount, type VueWrapper } from '@vue/test-utils';
import { VueQueryPlugin } from '@tanstack/vue-query';
import { nextTick, ref, type Component } from 'vue';
import { createMemoryHistory, createRouter } from 'vue-router';

const jsonApiMocks = vi.hoisted(() => ({
  create: vi.fn(),
  delete: vi.fn(),
  get: vi.fn(),
  list: vi.fn(),
  update: vi.fn(),
}));

const clientMocks = vi.hoisted(() => ({
  del: vi.fn(),
  get: vi.fn(),
  patch: vi.fn(),
  post: vi.fn(),
  put: vi.fn(),
}));

const knowledgeBlockFileMocks = vi.hoisted(() => ({
  delete: vi.fn(),
  list: vi.fn(),
  update: vi.fn(),
  upload: vi.fn(),
}));

vi.mock('@/api/client', async () => {
  const actual = await vi.importActual<typeof import('@/api/client')>('@/api/client');
  return {
    ...actual,
    api: {
      ...actual.api,
      del: clientMocks.del,
      get: clientMocks.get,
      patch: clientMocks.patch,
      post: clientMocks.post,
      put: clientMocks.put,
    },
  };
});

vi.mock('@/api/jsonApi', async () => {
  const actual = await vi.importActual<typeof import('@/api/jsonApi')>('@/api/jsonApi');
  return {
    ...actual,
    jsonApiCreate: jsonApiMocks.create,
    jsonApiDelete: jsonApiMocks.delete,
    jsonApiGet: jsonApiMocks.get,
    jsonApiList: jsonApiMocks.list,
    jsonApiUpdate: jsonApiMocks.update,
  };
});

vi.mock('@/api/knowledgeBlockFiles', async () => {
  const actual = await vi.importActual<typeof import('@/api/knowledgeBlockFiles')>('@/api/knowledgeBlockFiles');
  return {
    ...actual,
    deleteKnowledgeBlockFile: knowledgeBlockFileMocks.delete,
    listKnowledgeBlockFiles: knowledgeBlockFileMocks.list,
    updateKnowledgeBlockFile: knowledgeBlockFileMocks.update,
    uploadKnowledgeBlockFile: knowledgeBlockFileMocks.upload,
  };
});

import { HttpError } from '@/api/client';
import { setPreferredLocale } from '@/i18n';
import * as clipboard from '@/utils/clipboard';
import { usePersonalBotBindings } from '@/features/catalogs/model/usePersonalBotBindings';
import BotEditView from '@/views/catalogs/BotEditView.vue';
import BotKnowledgeBlocksSection from '@/features/catalogs/components/BotKnowledgeBlocksSection.vue';
import BotToolsSection from '@/features/catalogs/components/BotToolsSection.vue';
import KnowledgeBlockDetailsSection from '@/features/catalogs/components/knowledge-block/KnowledgeBlockDetailsSection.vue';
import KnowledgeBlockMainFields from '@/features/catalogs/components/knowledge-block/KnowledgeBlockMainFields.vue';
import KnowledgeBlockTabsNav from '@/features/catalogs/components/knowledge-block/KnowledgeBlockTabsNav.vue';
import ManagedSecretsSection from '@/features/catalogs/components/secrets/ManagedSecretsSection.vue';
import CrudHeader from '@/components/CrudHeader.vue';
import RemoteUpdateNotice from '@/components/RemoteUpdateNotice.vue';
import type { JsonApiSingleResponse } from '@/api/jsonApi';
import { useNavigationStack } from '@/features/stack/navigationStack';
import { serverStateKeys, serverStateQueryClient } from '@/features/serverState/queryClient';
import KnowledgeBlockEditView from '@/views/catalogs/KnowledgeBlockEditView.vue';
import LlmProviderEditView from '@/views/catalogs/LlmProviderEditView.vue';
import ToolInstanceEditView from '@/views/catalogs/ToolInstanceEditView.vue';

const responseUrlHints = {
  'https://api.openai.com/v1': 'OpenAI API key or Sign in with ChatGPT · HTTP',
  'wss://api.openai.com/v1': 'OpenAI API key or Sign in with ChatGPT · WebSocket',
  'https://chatgpt.com/backend-api/codex': 'OpenAI OAuth (Codex) · HTTP',
  'wss://chatgpt.com/backend-api/codex': 'OpenAI OAuth (Codex) · WebSocket',
};

const providerTypes = [
  {
    type: 'test-provider',
    label: 'Test provider',
    default_auth_method: 'api_key',
    auth_methods: [{ value: 'api_key', label: 'API key', credential: 'api_key' }],
    base_url_options: [],
    default_base_url: null,
    supports_model_discovery: false,
    supports_hosted_web_search: false,
  },
  {
    type: 'responses',
    label: 'Responses API',
    default_auth_method: 'api_key',
    auth_methods: [
      { value: 'api_key', label: 'API key', credential: 'api_key' },
      { value: 'openai_oauth_refresh_token', label: 'OpenAI OAuth (Codex)', credential: 'auth_data' },
      { value: 'chatgpt_oauth', label: 'Sign in with ChatGPT', credential: 'auth_data' },
    ],
    base_url_options: Object.keys(responseUrlHints),
    base_url_hints: responseUrlHints,
    default_base_url: 'https://api.openai.com/v1',
    supports_model_discovery: true,
    supports_hosted_web_search: true,
  },
  {
    type: 'responses_wss',
    label: 'Responses API (WSS)',
    default_auth_method: 'api_key',
    auth_methods: [{ value: 'api_key', label: 'API key', credential: 'api_key' }],
    base_url_options: ['https://api.openai.com/v1', 'wss://api.openai.com/v1'],
    default_base_url: 'https://api.openai.com/v1',
    supports_model_discovery: true,
    supports_hosted_web_search: true,
    selectable: false,
  },
];

const toolTypes = [
  {
    type: 'mcp-http',
    title: 'MCP HTTP',
    description: '',
    functions_mode: 'fixed',
    supports_discovery: false,
    supports_artifacts: false,
    supports_handoff: false,
    config_schema: {
      type: 'object',
      properties: {
        server_url: { type: 'string', title: 'Server URL' },
        open_headers: { type: 'object', 'x-ui': { widget: 'hidden' } },
        secret_header_names: { type: 'array', 'x-ui': { widget: 'hidden' } },
      },
    },
    secrets_schema: {
      type: 'object',
      properties: {
        bearer_token: {
          type: 'string',
          title: 'Bearer token',
        },
        secret_headers: {
          type: 'object',
          title: 'Secret headers',
          'x-ui': { widget: 'hidden' },
        },
      },
    },
    default_config: { server_url: '', open_headers: {}, secret_header_names: [] },
    fixed_functions: [],
  },
];

let activeToolTypes = toolTypes;

function readonlyDocument(type: string, attributes: Record<string, unknown>) {
  return {
    data: {
      id: '27',
      type,
      attributes: {
        ...attributes,
        can_edit: false,
        shared_incoming: true,
        shared_outgoing: false,
      },
      relationships: {
        functions: { data: [] },
        tag_bindings: { data: [] },
      },
    },
    included: [],
  };
}

function editableToolDocument(attributes: Record<string, unknown>) {
  return {
    data: {
      id: '27',
      type: 'tool-instances',
      attributes: {
        name: 'MCP tool',
        description: '',
        alias: 'mcp_tool',
        type: 'mcp-http',
        max_output_tokens: 20_000,
        rps_limit: null,
        secrets_present: ['secret_headers'],
        can_edit: true,
        shared_incoming: false,
        shared_outgoing: false,
        ...attributes,
      },
      relationships: {
        functions: { data: [] },
        tag_bindings: { data: [] },
      },
    },
    included: [],
  };
}

function discoveredToolDocument(attributes: Record<string, unknown> = {}): JsonApiSingleResponse {
  const document: JsonApiSingleResponse = editableToolDocument({
    config: { server_url: 'https://mcp.example.com' },
    last_discovered_at: '2026-10-02T12:00:00Z',
    last_discovery_error: '',
    ...attributes,
  });
  document.data.relationships!.functions = { data: [{ id: '101', type: 'tool-functions' }] };
  document.included = [{
    id: '101',
    type: 'tool-functions',
    attributes: {
      name: 'search',
      description: 'Search tool',
      enabled: true,
      parameters_schema: { type: 'object', properties: {} },
    },
  }];
  return document;
}

let wrapper: VueWrapper | null = null;

async function mountView(component: Component, path: string) {
  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: '/catalogs/bots/:id', component: { template: '<div />' } },
      { path: '/catalogs/knowledge-blocks/:id', component: { template: '<div />' } },
      { path: '/catalogs/llm-providers/:id', component: { template: '<div />' } },
      { path: '/catalogs/tools/:id', component: { template: '<div />' } },
    ],
  });
  await router.push(path);
  await router.isReady();

  wrapper = shallowMount(component, {
    global: {
      stubs: { EditableCombobox: false },
      plugins: [router, [VueQueryPlugin, { queryClient: serverStateQueryClient }]],
    },
  });
  await flushPromises();
  return wrapper;
}

function tabByText(view: VueWrapper, text: string) {
  const tab = view.findAll<HTMLButtonElement>('.tab').find((item) => item.text().includes(text));
  if (!tab) throw new Error(`Tab not found: ${text}`);
  return tab;
}

describe('shared read-only editor tabs', () => {
  beforeEach(() => {
    activeToolTypes = toolTypes;
    serverStateQueryClient.clear();
    useNavigationStack().reset();
    jsonApiMocks.create.mockReset();
    jsonApiMocks.delete.mockReset();
    jsonApiMocks.get.mockReset();
    jsonApiMocks.list.mockReset().mockResolvedValue({ data: [] });
    jsonApiMocks.update.mockReset();
    knowledgeBlockFileMocks.delete.mockReset();
    knowledgeBlockFileMocks.list.mockReset().mockResolvedValue({ attachments: [] });
    knowledgeBlockFileMocks.update.mockReset();
    knowledgeBlockFileMocks.upload.mockReset();
    clientMocks.get.mockReset().mockImplementation(async (path: string) => {
      if (path === '/api/bff/llm-provider-types') return { types: providerTypes };
      if (path === '/api/bff/tools/types') return { types: activeToolTypes };
      if (path === '/api/bff/me/groups') return { groups: [] };
      if (path.endsWith('/shares')) return { group_ids: [] };
      if (path.endsWith('/secrets')) {
        return {
          secrets: [
            { id: 1, external_id: 'secret-1', name: 'First', description: '', env_name: 'FIRST' },
            { id: 2, external_id: 'secret-2', name: 'Second', description: '', env_name: 'SECOND' },
          ],
        };
      }
      throw new Error(`Unexpected GET request: ${path}`);
    });
    clientMocks.del.mockReset();
    clientMocks.patch.mockReset();
    clientMocks.post.mockReset();
    clientMocks.put.mockReset();
  });

  afterEach(() => {
    wrapper?.unmount();
    wrapper = null;
    serverStateQueryClient.clear();
    useNavigationStack().reset();
    vi.useRealTimers();
  });

  it('adds owned blocks and tools to a shared bot without editing the bot or requiring a matching alias', async () => {
    jsonApiMocks.get.mockResolvedValue(readonlyDocument('bots', { name: 'Shared bot' }));
    jsonApiMocks.list.mockImplementation(async (path: string) => ({ data:
      path === '/api/ash/tool-instances' || path === '/api/ash/knowledge-blocks'
        ? [
          { id: '5', type: path.split('/').pop(), attributes: { name: 'Mine', alias: 'my_unrelated_alias', can_edit: true } },
          { id: '6', type: path.split('/').pop(), attributes: { name: 'Private to someone else', can_edit: false } },
        ] : [],
    }));
    jsonApiMocks.create.mockResolvedValue({ data: { id: '100' } });
    const view = await mountView(BotEditView, '/catalogs/bots/27');
    expect(view.get<HTMLInputElement>('input.full').attributes('disabled')).toBeDefined();
    await tabByText(view, 'Blocks').trigger('click');
    const [base, personal] = view.findAllComponents(BotKnowledgeBlocksSection);
    expect(base!.props('sharedReadonly')).toBe(true);
    expect(personal!.props('sharedReadonly')).toBe(false);
    expect(personal!.props('knowledgeBlocks').map((row) => row.id)).toEqual([5]);
    personal!.vm.$emit('add-blocks', [5, 6]);
    await flushPromises();
    expect(jsonApiMocks.create).toHaveBeenCalledExactlyOnceWith('/api/ash/bot-user-knowledge-blocks', 'bot-user-knowledge-blocks', {
      bot_id: 27, knowledge_block_id: 5, enabled: true, sequence: 0,
    });
    personal!.vm.$emit('set-enabled', 100, false);
    await flushPromises();
    expect(jsonApiMocks.update).toHaveBeenCalledExactlyOnceWith('/api/ash/bot-user-knowledge-blocks', 'bot-user-knowledge-blocks', 100, { enabled: false });
    await tabByText(view, 'Tools').trigger('click');
    const [tools, myTools] = view.findAllComponents(BotToolsSection);
    expect(tools!.props('sortedToolBindings')).toEqual([]);
    const library = myTools!.props('selectableTools')!;
    expect(library.map((row) => row.id)).toEqual([5]);
    await myTools!.props('addToolBindings')(library);
    await flushPromises();
    expect(jsonApiMocks.create).toHaveBeenLastCalledWith('/api/ash/bot-user-tool-bindings', 'bot-user-tool-bindings', {
      bot_id: 27, tool_instance_id: 5, enabled: true, sequence: 0,
    });
    expect(view.getComponent(CrudHeader).props('dirty')).toBe(false);
    view.getComponent(CrudHeader).vm.$emit('save');
    await flushPromises();
    expect(jsonApiMocks.update).toHaveBeenCalledTimes(1);
  });

  it('preserves the order of densely ranked personal bindings if preparing a move fails', async () => {
    const list = usePersonalBotBindings(ref(27), 'tool_instance');
    list.hydrate([1, 2, 3].map((id) => ({ id: String(id), type: 'bot-user-tool-bindings',
      attributes: { tool_instance_id: id + 100, enabled: true, sequence: 0 } })));
    jsonApiMocks.update.mockResolvedValueOnce({}).mockRejectedValueOnce(new Error('Unavailable'));
    await list.move(3, -1);
    expect(list.error.value).not.toBe('');
    expect(list.rows.value.map((row) => row.id)).toEqual([1, 2, 3]);
    jsonApiMocks.update.mockResolvedValue({});
    await list.move(3, -1);
    expect(list.error.value).toBe('');
    expect(list.rows.value.map((row) => row.id)).toEqual([1, 3, 2]);
  });

  it('keeps publication out of ordinary bot and binding updates', async () => {
    const document: JsonApiSingleResponse = {
      data: {
        id: '27', type: 'bots', attributes: { can_edit: true, name: 'Owned bot' },
        relationships: { tool_bindings: { data: [{ type: 'bot-tool-bindings', id: '101' }] } },
      },
      included: [{ id: '101', type: 'bot-tool-bindings', attributes: { tool_instance_id: 5, enabled: true, shared: true } }],
    };
    jsonApiMocks.get.mockResolvedValue(document);
    jsonApiMocks.update.mockResolvedValue(document);
    const view = await mountView(BotEditView, '/catalogs/bots/27');
    await view.get('input.full').setValue('New name');
    view.getComponent(CrudHeader).vm.$emit('save');
    await flushPromises();
    const first = jsonApiMocks.update.mock.calls[0]![3];
    expect(first).not.toHaveProperty('tool_bindings');
    expect(first).not.toHaveProperty('knowledge_block_bindings');
    await tabByText(view, 'Tools').trigger('click');
    view.getComponent(BotToolsSection).vm.$emit('toggle-tool-binding', 101, false);
    await nextTick();
    view.getComponent(CrudHeader).vm.$emit('save');
    await flushPromises();
    expect(jsonApiMocks.update.mock.calls[1]![3].tool_bindings).toEqual([{ id: 101, tool_instance_id: 5, enabled: false }]);
  });

  it('switches LLM provider tabs while keeping its fields disabled', async () => {
    jsonApiMocks.get.mockResolvedValue(
      readonlyDocument('llm-providers', {
        name: 'Shared provider',
        custom_headers: { 'X-Test': 'not-shown' },
        type: 'test-provider',
        auth_method: 'api_key',
        base_url: 'https://example.com',
        credentials_present: ['api_key'],
      })
    );

    const view = await mountView(LlmProviderEditView, '/catalogs/llm-providers/27');
    await vi.waitFor(() => expect(view.text()).toContain('This provider is read-only.'));

    expect(view.find('.header-editor').exists()).toBe(false);
    const credentialsTab = tabByText(view, 'Credentials');
    expect(credentialsTab.element.closest('fieldset[disabled]')).toBeNull();
    expect(view.get<HTMLInputElement>('input.full').element.closest('fieldset[disabled]')).not.toBeNull();

    credentialsTab.element.click();
    await nextTick();
    expect(tabByText(view, 'Credentials').classes()).toContain('active');
  });

  it('edits provider headers, rejects case-insensitive duplicates and clears all overrides', async () => {
    const document = readonlyDocument('llm-providers', { name: 'Provider', type: 'test-provider' });
    const attributes = { ...document.data.attributes, can_edit: true, custom_headers: { 'User-Agent': 'custom-agent' } };
    const saved = { data: { ...document.data, attributes } };
    jsonApiMocks.get.mockResolvedValue(saved);
    jsonApiMocks.update.mockImplementation(async (_path, _type, _id, changes) => {
      Object.assign(attributes, changes);
      return saved;
    });
    const view = await mountView(LlmProviderEditView, '/catalogs/llm-providers/27');
    await tabByText(view, 'Settings').trigger('click');
    const input = (label: string) => view.get<HTMLInputElement>(`[aria-label="${label}"]`);
    expect(input('Header 1 value').element.value).toBe('custom-agent');
    expect(input('Header 1 value').attributes('type')).toBe('password');
    await view.get<HTMLInputElement>('input.full').setValue('Another provider name');
    view.getComponent(CrudHeader).vm.$emit('save');
    await flushPromises();
    expect(jsonApiMocks.update.mock.calls[0]?.[3]).not.toHaveProperty('custom_headers');
    jsonApiMocks.update.mockClear();

    await input('Header 1 value').setValue('another-agent');
    await view.get('.add-header').trigger('click');
    await input('Header 2 name').setValue('user-agent');
    view.getComponent(CrudHeader).vm.$emit('save');
    await nextTick();
    expect(view.text()).toContain('Header 2: the name is duplicated.');
    expect(jsonApiMocks.update).not.toHaveBeenCalled();

    await input('Header 2 name').setValue('X-Empty');
    view.getComponent(CrudHeader).vm.$emit('save');
    await flushPromises();
    expect(jsonApiMocks.update.mock.calls[0]?.[3].custom_headers).toEqual({ 'User-Agent': 'another-agent', 'X-Empty': '' });

    for (const button of view.findAll('.header-row button')) await button.trigger('click');
    view.getComponent(CrudHeader).vm.$emit('save');
    await flushPromises();
    expect(jsonApiMocks.update.mock.calls[1]?.[3].custom_headers).toEqual({});
  });

  describe('Responses provider credentials', () => {
    const registration = { ext_agent_host_id: 'urn:uuid:example', client_id: 'oaiapp_example' };
    const authData = {
      ...registration, version: 1, subject: 'subject', email: 'a@example.org',
      access_token: 'secret-access', refresh_token: 'secret-refresh', id_token: 'secret-id',
      expires_at: 1999999999, earliest_refresh_at: 1888888888, scopes: ['chatgpt.tokens.use.direct'],
    };

    async function editProvider(attributes: Record<string, unknown> = {}) {
      const document = { data: { id: '27', type: 'llm-providers', attributes: {
        name: 'Responses', type: 'responses', auth_method: 'chatgpt_oauth', can_edit: true,
        base_url: 'https://custom.example/v1', credentials_present: ['auth_data'], ...attributes,
      } } };
      jsonApiMocks.get.mockResolvedValue(document);
      jsonApiMocks.update.mockResolvedValue(document);
      const view = await mountView(LlmProviderEditView, '/catalogs/llm-providers/27');
      await tabByText(view, 'Credentials').trigger('click');
      return view;
    }

    const secret = (view: VueWrapper) => view.get<HTMLInputElement>('input[type="password"]');
    async function save(view: VueWrapper) {
      view.getComponent(CrudHeader).vm.$emit('save');
      await flushPromises();
    }

    it('creates a ChatGPT provider without reusing a previously entered API key', async () => {
      const document = { data: { id: '27', type: 'llm-providers', attributes: {
        name: 'New provider', type: 'responses', auth_method: 'chatgpt_oauth',
        base_url: 'https://api.openai.com/v1', credentials_present: ['auth_data'],
      } } };
      jsonApiMocks.create.mockResolvedValue(document);
      jsonApiMocks.get.mockResolvedValue(document);
      const view = await mountView(LlmProviderEditView, '/catalogs/llm-providers/new');
      await view.get('input.full').setValue('New provider');
      await tabByText(view, 'Settings').trigger('click');
      await view.get('select').setValue('responses');
      await tabByText(view, 'Credentials').trigger('click');
      await secret(view).setValue('unused-api-key');
      await view.get('select').setValue('chatgpt_oauth');
      expect(secret(view).element.value).toBe('');
      await secret(view).setValue(JSON.stringify(authData));
      await save(view);
      expect(jsonApiMocks.create.mock.calls[0][2]).toEqual({
        name: 'New provider', type: 'responses', base_url: 'https://api.openai.com/v1',
        auth_method: 'chatgpt_oauth', auth_data: authData,
      });
    });

    it('accepts masked Authenticator JSON, preserves the URL and omits write-only data on subsequent saves', async () => {
      const view = await editProvider();
      expect(view.text()).toContain('one provider only');
      expect(view.text()).toContain('https://api.openai.com/v1');
      expect(view.text()).toContain('wss://api.openai.com/v1');
      expect(view.get('a').attributes('href')).toBe('https://chatgpt.com/settings/usage');
      expect(view.find('.reconnect').exists()).toBe(false);
      expect(secret(view).attributes('autocomplete')).toBe('off');
      expect(secret(view).element.value).toBe('');
      await secret(view).setValue(JSON.stringify(authData));
      expect(view.text()).not.toContain('secret-access');
      await save(view);
      expect(jsonApiMocks.update.mock.calls[0][3]).toEqual({
        name: 'Responses', type: 'responses', base_url: 'https://custom.example/v1',
        auth_method: 'chatgpt_oauth', auth_data: authData,
      });
      expect(secret(view).element.value).toBe('');
      await view.get('input.full').setValue('Renamed');
      await save(view);
      expect(jsonApiMocks.update.mock.calls[1][3]).not.toHaveProperty('auth_data');
    });

    it('rejects malformed JSON and non-objects without displaying input or parser diagnostics', async () => {
      const view = await editProvider();
      for (const value of ['secret-invalid', '["secret-value"]', 'null', '"secret-string"', '1']) {
        await secret(view).setValue(value);
        await tabByText(view, 'Settings').trigger('click');
        await save(view);
        expect(view.get('[role="alert"]').text()).toBe('Paste a valid JSON object from IC Authenticator.');
        expect(view.text()).not.toContain('secret-');
      }
      expect(jsonApiMocks.update).not.toHaveBeenCalled();
      await secret(view).setValue('{}');
      await save(view);
      expect(jsonApiMocks.update.mock.calls[0][3].auth_data).toEqual({});
    });

    it('does not expose rejected OAuth data in API errors', async () => {
      const view = await editProvider();
      await secret(view).setValue(JSON.stringify(authData));
      const rejection = new HttpError({
        status: 422, statusText: 'Invalid', bodyText: '', bodyJson: { errors: [
          { detail: 'Invalid secret-access', source: { pointer: '/data/attributes/auth_data' } },
          { detail: 'Invalid secret-refresh' },
        ] },
      });
      jsonApiMocks.update.mockRejectedValueOnce(rejection);
      await tabByText(view, 'Settings').trigger('click');
      await save(view);
      expect(jsonApiMocks.update.mock.calls[0][5].showErrorBanner(rejection)).toBe(false);
      expect(view.get('[role="alert"]').text()).toContain('IC Authenticator');
      expect(view.text()).not.toContain('secret-');
    });

    it('does not reuse drafts or stored auth_data across OAuth methods and wraps the Codex token', async () => {
      const view = await editProvider();
      await secret(view).setValue(JSON.stringify(authData));
      await view.get('select').setValue('openai_oauth_refresh_token');
      expect(view.text()).toContain('Refresh token');
      expect(view.find('a').exists()).toBe(false);
      expect(secret(view).element.value).toBe('');
      expect(view.get('.badge').text()).toBe('not set');
      expect(view.get('button.danger').attributes('disabled')).toBeDefined();
      await save(view);
      expect(jsonApiMocks.update).not.toHaveBeenCalled();
      await secret(view).setValue('  first-token  ');
      await view.get('select').setValue('chatgpt_oauth');
      expect(secret(view).element.value).toBe('');
      expect(view.get('.badge').text()).toBe('set');
      await view.get('select').setValue('openai_oauth_refresh_token');
      await secret(view).setValue('  next-token  ');
      await save(view);
      expect(jsonApiMocks.update.mock.calls[0][3]).toEqual({
        name: 'Responses', type: 'responses', base_url: 'https://custom.example/v1',
        auth_method: 'openai_oauth_refresh_token', auth_data: { refresh_token: 'next-token' },
      });
    });

    it('clears only explicitly and discards clear flags and OAuth input when switching to API key', async () => {
      const view = await editProvider({ auth_method: 'openai_oauth_refresh_token' });
      await view.get('button.danger').trigger('click');
      expect(view.getComponent(CrudHeader).props('dirty')).toBe(true);
      await save(view);
      expect(jsonApiMocks.update.mock.calls[0][3].auth_data).toBeNull();
      await view.get('button.danger').trigger('click');
      await view.get('select').setValue('chatgpt_oauth');
      await save(view);
      expect(jsonApiMocks.update).toHaveBeenCalledTimes(1);
      await secret(view).setValue(JSON.stringify(authData));
      await view.get('select').setValue('api_key');
      expect(secret(view).element.value).toBe('');
      await secret(view).setValue('  test-key  ');
      await save(view);
      expect(jsonApiMocks.update.mock.calls[1][3]).toEqual({
        name: 'Responses', type: 'responses', base_url: 'https://custom.example/v1',
        auth_method: 'api_key', api_key: 'test-key',
      });
    });

    it('copies only the two registration IDs for Reconnect, not the draft or extra fields', async () => {
      const copy = vi.spyOn(clipboard, 'copyTextWithFallback').mockResolvedValue(true);
      const view = await editProvider({ chatgpt_registration: { ...registration, extra: 'not-for-copy' } });
      await secret(view).setValue(JSON.stringify(authData));
      await view.get('.reconnect button').trigger('click');
      await flushPromises();
      expect(copy.mock.calls[0][0]).toBe(JSON.stringify(registration));
      expect(view.get('.reconnect button').text()).toBe('Copied');
      await view.get('select').setValue('openai_oauth_refresh_token');
      expect(view.find('.reconnect').exists()).toBe(false);
    });

    it('does not offer Reconnect in a read-only provider', async () => {
      const view = await editProvider({ can_edit: false, chatgpt_registration: registration });
      expect(view.find('.reconnect').exists()).toBe(false);
    });

    it('translates hints by exact URL without changing the selected value or restricting manual input', async ({ onTestFinished }) => {
      onTestFinished(() => setPreferredLocale(null));
      const view = await editProvider();
      await tabByText(view, 'Settings').trigger('click');
      await view.get('.combo-box__toggle').trigger('click');
      expect(view.findAll('.combo-box__hint').map((el) => el.text())).toEqual(Object.values(responseUrlHints));
      setPreferredLocale('ru');
      await nextTick();
      expect(view.get('.combo-box__hint').text()).toBe('API-ключ OpenAI или вход через ChatGPT · HTTP');
      expect(view.findAll('.combo-box__hint')[1].text()).toBe('API-ключ OpenAI или вход через ChatGPT · WebSocket');
      await view.findAll('.combo-box__option')[1].trigger('click');
      const url = view.get<HTMLInputElement>('.combo-box__input');
      expect(url.element.value).toBe('wss://api.openai.com/v1');
      await url.setValue('https://other.example/v1');
      await save(view);
      expect(jsonApiMocks.update.mock.calls[0][3].base_url).toBe('https://other.example/v1');
    });
  });

  it('hides a non-selectable provider type for other provider records', async () => {
    jsonApiMocks.get.mockResolvedValue(
      readonlyDocument('llm-providers', {
        name: 'Responses provider',
        type: 'responses',
        auth_method: 'api_key',
        base_url: 'wss://api.openai.com/v1',
        credentials_present: ['api_key'],
      })
    );

    const view = await mountView(LlmProviderEditView, '/catalogs/llm-providers/27');
    await tabByText(view, 'Settings').trigger('click');
    await vi.waitFor(() => expect(view.text()).toContain('Responses API'));

    const optionLabels = view.findAll('option').map((option) => option.text());
    expect(optionLabels).toContain('Responses API');
    expect(optionLabels).not.toContain('Responses API (WSS)');
  });

  it('keeps the current legacy non-selectable provider type editable', async () => {
    jsonApiMocks.get.mockResolvedValue(
      readonlyDocument('llm-providers', {
        name: 'Legacy Responses provider',
        type: 'responses_wss',
        auth_method: 'api_key',
        base_url: 'https://api.openai.com/v1',
        credentials_present: ['api_key'],
      })
    );

    const view = await mountView(LlmProviderEditView, '/catalogs/llm-providers/27');
    await tabByText(view, 'Settings').trigger('click');
    await vi.waitFor(() => expect(view.text()).toContain('Responses API (WSS)'));

    const optionLabels = view.findAll('option').map((option) => option.text());
    expect(optionLabels).toContain('Responses API');
    expect(optionLabels).toContain('Responses API (WSS)');
  });

  it('switches tool tabs while keeping its fields disabled', async () => {
    jsonApiMocks.get.mockResolvedValue(
      readonlyDocument('tool-instances', {
        name: 'Shared tool',
        description: 'Description',
        alias: 'shared_tool',
        type: 'mcp-http',
        config: {
          server_url: 'https://mcp.example.com',
          open_headers: { 'X-Tenant-ID': 'tenant-42' },
          secret_header_names: ['X-API-Key'],
        },
        max_output_tokens: 20_000,
        rps_limit: null,
        secrets_present: ['secret_headers'],
      })
    );

    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await vi.waitFor(() => expect(view.text()).toContain('This tool is read-only.'));

    const openHeaders = view.get('[data-testid="open-headers-editor"]');
    const openHeaderInputs = openHeaders.findAll<HTMLInputElement>('input');
    expect(openHeaderInputs.map((input) => input.element.value)).toEqual(['X-Tenant-ID', 'tenant-42']);
    expect(openHeaders.element.closest('fieldset[disabled]')).not.toBeNull();

    const credentialsTab = tabByText(view, 'Credentials');
    credentialsTab.element.click();
    await nextTick();

    const secretHeaders = view.get('[data-testid="secret-headers-editor"]');
    const secretHeaderInputs = secretHeaders.findAll<HTMLInputElement>('input');
    expect(secretHeaderInputs[0]?.element.value).toBe('X-API-Key');
    expect(secretHeaderInputs[1]?.element.value).toBe('');
    expect(secretHeaderInputs[1]?.attributes('type')).toBe('password');
    expect(secretHeaders.element.closest('fieldset[disabled]')).not.toBeNull();
    expect(secretHeaders.text()).toContain('stored');

    const descriptionTab = tabByText(view, 'Description');
    expect(descriptionTab.element.closest('fieldset[disabled]')).toBeNull();
    expect(view.get<HTMLInputElement>('input.full').element.closest('fieldset[disabled]')).not.toBeNull();

    descriptionTab.element.click();
    await nextTick();
    expect(tabByText(view, 'Description').classes()).toContain('active');
  });

  it('saves MCP open headers and patches secret header values separately', async () => {
    const originalConfig = {
      server_url: 'https://mcp.example.com',
      open_headers: { 'X-Tenant-ID': 'tenant-42' },
      secret_header_names: ['X-Keep', 'X-Remove'],
    };
    jsonApiMocks.get.mockResolvedValue(editableToolDocument({ config: originalConfig }));
    jsonApiMocks.update.mockImplementation(async (_path, _type, _id, attributes) =>
      editableToolDocument(attributes)
    );

    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await tabByText(view, 'General').trigger('click');
    await vi.waitFor(() => expect(view.find('[data-testid="open-headers-editor"]').exists()).toBe(true));

    const openInputs = view.get('[data-testid="open-headers-editor"]').findAll<HTMLInputElement>('input');
    await openInputs[1]?.setValue('tenant-84');

    await tabByText(view, 'Credentials').trigger('click');
    let secretEditor = view.get('[data-testid="secret-headers-editor"]');
    const initialSecretRows = secretEditor.findAll('.mcp-header-row');
    await initialSecretRows[1]?.get('button.danger').trigger('click');
    await secretEditor.get('button.mcp-add-header').trigger('click');

    secretEditor = view.get('[data-testid="secret-headers-editor"]');
    const secretInputs = secretEditor.findAll<HTMLInputElement>('input');
    await secretInputs[2]?.setValue('X-New');
    await secretInputs[3]?.setValue('new-secret');

    view.getComponent(CrudHeader).vm.$emit('save');
    await vi.waitFor(() => expect(jsonApiMocks.update).toHaveBeenCalledTimes(1));

    const attributes = jsonApiMocks.update.mock.calls[0]?.[3];
    expect(attributes).toMatchObject({
      config: {
        server_url: 'https://mcp.example.com',
        open_headers: { 'X-Tenant-ID': 'tenant-84' },
        secret_header_names: ['X-Keep', 'X-New'],
      },
      secrets: {
        secret_headers: {
          'X-Remove': '',
          'X-New': 'new-secret',
        },
      },
    });
    expect(attributes.secrets.secret_headers).not.toHaveProperty('X-Keep');
  });

  it('stages function flags across tabs and saves only the changed flags', async () => {
    activeToolTypes = toolTypes.map((type) => ({ ...type, functions_mode: 'stored', supports_discovery: true }));
    const saved = discoveredToolDocument();
    jsonApiMocks.get.mockImplementation(async () => structuredClone(saved));
    clientMocks.patch.mockImplementation(async (_path, flags) => {
      Object.assign(saved.included![0]!.attributes!, flags);
      return { id: 101, ...saved.included![0]!.attributes };
    });
    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await tabByText(view, 'Functions').trigger('click');
    const header = view.getComponent(CrudHeader);
    const enabled = () => view.get<HTMLInputElement>('input[type="checkbox"]:not([aria-label])');
    const interrupt = () => view.get<HTMLInputElement>('input[aria-label="Automatically interrupt on steering"]');

    await enabled().setValue(false);
    expect(header.props('dirty')).toBe(true);
    expect(view.get('.tool-discover-button').attributes('disabled')).toBeDefined();
    await enabled().setValue(true);
    expect(header.props('dirty')).toBe(false);

    await enabled().setValue(false);
    await interrupt().setValue(true);
    await tabByText(view, 'General').trigger('click');
    await tabByText(view, 'Functions').trigger('click');
    expect(enabled().element.checked).toBe(false);
    expect(interrupt().element.checked).toBe(true);
    header.vm.$emit('cancel');
    await nextTick();
    expect(enabled().element.checked).toBe(true);
    expect(interrupt().element.checked).toBe(false);
    expect(header.props('dirty')).toBe(false);
    expect(clientMocks.patch).not.toHaveBeenCalled();

    await interrupt().setValue(true);
    header.vm.$emit('save');
    await flushPromises();
    expect(clientMocks.patch).toHaveBeenCalledExactlyOnceWith('/api/bff/tool-functions/101', { safe_to_interrupt: true });
    expect(enabled().element.checked).toBe(true);
    expect(interrupt().element.checked).toBe(true);
    expect(header.props('dirty')).toBe(false);
    expect(jsonApiMocks.update).not.toHaveBeenCalled();
    expect(clientMocks.post).not.toHaveBeenCalled();
  });

  it('protects pending function flags until the user reloads a remote update', async () => {
    activeToolTypes = toolTypes.map((type) => ({ ...type, functions_mode: 'stored' }));
    jsonApiMocks.get.mockResolvedValue(discoveredToolDocument());
    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await tabByText(view, 'Functions').trigger('click');
    const enabled = view.get<HTMLInputElement>('input[type="checkbox"]:not([aria-label])');
    await enabled.setValue(false);

    const remote = discoveredToolDocument({ name: 'Renamed remotely' });
    jsonApiMocks.get.mockResolvedValue(remote);
    serverStateQueryClient.setQueryData(serverStateKeys.detail('tool-instances', 27, 'editor-document'), remote);
    await flushPromises();
    expect(view.get<HTMLInputElement>('input.full').element.value).toBe('MCP tool');
    expect(enabled.element.checked).toBe(false);
    view.getComponent(RemoteUpdateNotice).vm.$emit('reload');
    await flushPromises();
    expect(view.get<HTMLInputElement>('input.full').element.value).toBe('Renamed remotely');
    expect(enabled.element.checked).toBe(true);
    expect(view.getComponent(CrudHeader).props('dirty')).toBe(false);
    expect(clientMocks.patch).not.toHaveBeenCalled();
  });

  it('does not expose automatic interruption for background-start wrappers', async () => {
    activeToolTypes = toolTypes.map((type) => ({ ...type, functions_mode: 'stored', supports_discovery: true }));
    const document = discoveredToolDocument();
    document.included![0]!.attributes!.execution_mode = 'background';
    jsonApiMocks.get.mockResolvedValue(document);
    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await tabByText(view, 'Functions').trigger('click');
    expect(view.find('input[aria-label="Automatically interrupt on steering"]').exists()).toBe(false);
  });

  it('retries only unsaved functions after a partial save', async () => {
    activeToolTypes = toolTypes.map((type) => ({ ...type, functions_mode: 'stored', supports_discovery: true }));
    const saved = discoveredToolDocument();
    saved.data.relationships!.functions!.data = [
      { id: '101', type: 'tool-functions' }, { id: '102', type: 'tool-functions' },
    ];
    saved.included!.push({ ...saved.included![0]!, id: '102', attributes: { name: 'fetch', enabled: true } });
    jsonApiMocks.get.mockImplementation(async () => structuredClone(saved));
    const alert = vi.spyOn(window, 'alert').mockImplementation(() => undefined);
    clientMocks.patch.mockImplementation(async (path, flags) => {
      const row = saved.included!.find((item) => path.endsWith('/' + item.id))!;
      if (row.id === '102' && clientMocks.patch.mock.calls.length === 2) throw new Error('Unavailable');
      Object.assign(row.attributes!, flags);
      return { id: Number(row.id), ...row.attributes };
    });

    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await tabByText(view, 'Functions').trigger('click');
    const header = view.getComponent(CrudHeader);
    const enabled = view.findAll<HTMLInputElement>('input[type="checkbox"]:not([aria-label])');
    await enabled[0]!.setValue(false);
    await enabled[1]!.setValue(false);
    header.vm.$emit('save');
    await flushPromises();
    expect(alert).toHaveBeenCalledWith('Unavailable');
    expect(header.props('dirty')).toBe(true);
    expect(enabled.map((input) => input.element.checked)).toEqual([false, false]);
    header.vm.$emit('save');
    await flushPromises();
    expect(clientMocks.patch.mock.calls).toEqual([
      ['/api/bff/tool-functions/101', { enabled: false }],
      ['/api/bff/tool-functions/102', { enabled: false }],
      ['/api/bff/tool-functions/102', { enabled: false }],
    ]);
    expect(header.props('dirty')).toBe(false);
    expect(enabled.map((input) => input.element.checked)).toEqual([false, false]);
  });

  it('does not allow shared readers to change automatic interruption', async () => {
    activeToolTypes = toolTypes.map((type) => ({ ...type, functions_mode: 'stored', supports_discovery: true }));
    const document = discoveredToolDocument({ can_edit: false, shared_incoming: true });
    jsonApiMocks.get.mockResolvedValue(document);
    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await tabByText(view, 'Functions').trigger('click');
    const checkbox = view.get<HTMLInputElement>('input[aria-label="Automatically interrupt on steering"]');
    expect(checkbox.attributes('disabled')).toBeDefined();
    await checkbox.setValue(true);
    expect(clientMocks.patch).not.toHaveBeenCalled();
  });

  it('keeps the MCP form populated after discovery when the detail document is unchanged', async () => {
    activeToolTypes = toolTypes.map((toolType) => ({
      ...toolType,
      functions_mode: 'stored',
      supports_discovery: true,
    }));
    const document = editableToolDocument({
      description: 'Discovery regression fixture',
      config: {
        server_url: 'https://mcp.example.com',
        open_headers: { 'X-Tenant-ID': 'tenant-42' },
        secret_header_names: ['X-API-Key'],
      },
    });
    jsonApiMocks.get.mockResolvedValue(document);
    clientMocks.post.mockResolvedValue({
      tool_instance_id: 27,
      created: 0,
      updated: 1,
      deleted: 0,
      total: 1,
      functions: [{ id: 101 }],
    });

    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await vi.waitFor(() => expect(view.get<HTMLInputElement>('input.full').element.value).toBe('MCP tool'));
    await tabByText(view, 'Functions').trigger('click');
    await view.get('.tool-discover-button').trigger('click');
    await vi.waitFor(() => expect(clientMocks.post).toHaveBeenCalledTimes(1));
    await flushPromises();

    await tabByText(view, 'General').trigger('click');
    expect(view.get<HTMLInputElement>('input.full').element.value).toBe('MCP tool');
    expect(view.get<HTMLInputElement>('input[type="url"]').element.value).toBe('https://mcp.example.com');
    expect(view.get<HTMLInputElement>('[data-testid="open-headers-editor"] input').element.value).toBe('X-Tenant-ID');
  });

  it('marks the functions tab and discovery button when a saved tool has no functions', async () => {
    activeToolTypes = toolTypes.map((toolType) => ({
      ...toolType,
      functions_mode: 'stored',
      supports_discovery: true,
    }));
    jsonApiMocks.get.mockResolvedValue(editableToolDocument({ config: {} }));

    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await vi.waitFor(() => expect(tabByText(view, 'Functions').find('.tool-discovery-warning').exists()).toBe(true));
    expect(view.findAll('.tab').map((tab) => tab.text())).toEqual([
      'General',
      'Credentials',
      '! Functions (0)',
      'Description',
      'Details',
    ]);

    await tabByText(view, 'Functions').trigger('click');
    expect(view.get('.tool-discover-button').find('.tool-discovery-warning').exists()).toBe(true);
    expect(view.findAll('.tool-discovery-warning')).toHaveLength(2);
  });

  it.each(['new', '27'])('discovers MCP functions after saving %s and clears the warning', async (id) => {
    activeToolTypes = toolTypes.map((type) => ({ ...type, functions_mode: 'stored', supports_discovery: true }));
    const saved = editableToolDocument({ config: { server_url: 'https://mcp.example.com' } });
    jsonApiMocks.get.mockResolvedValue(saved);
    jsonApiMocks.create.mockResolvedValue(saved);
    jsonApiMocks.update.mockResolvedValue(saved);
    let finishDiscovery!: () => void;
    clientMocks.post.mockImplementation(() => new Promise((resolve) => {
      finishDiscovery = () => {
        jsonApiMocks.get.mockResolvedValue(discoveredToolDocument());
        resolve({ created: 1, updated: 0, deleted: 0, total: 1 });
      };
    }));

    const view = await mountView(ToolInstanceEditView, `/catalogs/tools/${id}`);
    await tabByText(view, 'General').trigger('click');
    await view.get<HTMLInputElement>('input.full').setValue('MCP tool');
    await view.get<HTMLInputElement>('input[type="url"]').setValue('https://mcp.example.com');
    view.getComponent(CrudHeader).vm.$emit('save');
    await vi.waitFor(() => expect(clientMocks.post).toHaveBeenCalledExactlyOnceWith('/api/bff/tools/27/discover', {}));
    const save = id === 'new' ? jsonApiMocks.create : jsonApiMocks.update;
    expect(view.vm.$route.params.id).toBe(id);
    expect(save).toHaveBeenCalledOnce();
    expect(save.mock.invocationCallOrder[0]).toBeLessThan(clientMocks.post.mock.invocationCallOrder[0]!);
    expect(view.find('.tool-discovery-warning').exists()).toBe(false);
    expect(view.getComponent(CrudHeader).props('saving')).toBe(true);

    finishDiscovery();
    await flushPromises();
    expect(tabByText(view, 'Functions').text()).toBe('Functions (1)');
    expect(view.find('.tool-discovery-warning').exists()).toBe(false);
    expect(view.getComponent(CrudHeader).props('saving')).toBe(false);
    expect(view.getComponent(CrudHeader).props('dirty')).toBe(false);
    expect(view.vm.$route.params.id).toBe('27');
  });

  it('keeps saved MCP settings when automatic discovery fails and allows a manual retry', async () => {
    activeToolTypes = toolTypes.map((type) => ({ ...type, functions_mode: 'stored', supports_discovery: true }));
    const saved = editableToolDocument({ config: { server_url: 'https://mcp.example.com' } });
    jsonApiMocks.get.mockResolvedValue(saved);
    jsonApiMocks.update.mockResolvedValue(saved);
    clientMocks.post.mockImplementationOnce(async () => {
      jsonApiMocks.get.mockResolvedValue(editableToolDocument({
        config: { server_url: 'https://mcp.example.com' },
        last_discovery_error: 'MCP unavailable',
      }));
      throw new Error('MCP unavailable');
    });
    vi.spyOn(console, 'error').mockImplementation(() => undefined);

    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await tabByText(view, 'General').trigger('click');
    view.getComponent(CrudHeader).vm.$emit('save');
    await vi.waitFor(() => expect(view.text()).toContain('Discovery error: MCP unavailable'));
    expect(view.get<HTMLInputElement>('input[type="url"]').element.value).toBe('https://mcp.example.com');
    expect(view.getComponent(CrudHeader).props('dirty')).toBe(false);
    expect(view.getComponent(CrudHeader).props('saving')).toBe(false);

    clientMocks.post.mockImplementation(async () => {
      jsonApiMocks.get.mockResolvedValue(discoveredToolDocument());
      return { created: 1, updated: 0, deleted: 0, total: 1 };
    });
    await tabByText(view, 'Functions').trigger('click');
    await view.get('.tool-discover-button').trigger('click');
    await flushPromises();
    expect(tabByText(view, 'Functions').text()).toBe('Functions (1)');
    expect(view.find('.tool-discovery-warning').exists()).toBe(false);
  });

  it('does not discover MCP functions when saving fails', async () => {
    activeToolTypes = toolTypes.map((type) => ({ ...type, functions_mode: 'stored', supports_discovery: true }));
    jsonApiMocks.get.mockResolvedValue(editableToolDocument({ config: { server_url: 'https://mcp.example.com' } }));
    jsonApiMocks.update.mockRejectedValue(new Error('Save failed'));
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    vi.spyOn(window, 'alert').mockImplementation(() => undefined);
    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await view.get<HTMLInputElement>('input.full').setValue('Unsaved MCP');
    view.getComponent(CrudHeader).vm.$emit('save');
    await flushPromises();
    expect(jsonApiMocks.update).toHaveBeenCalledOnce();
    expect(clientMocks.post).not.toHaveBeenCalled();
    expect(view.getComponent(CrudHeader).props('dirty')).toBe(true);
  });

  it('preserves edits made while manual MCP discovery is running', async () => {
    activeToolTypes = toolTypes.map((type) => ({ ...type, functions_mode: 'stored', supports_discovery: true }));
    const saved = editableToolDocument({ config: { server_url: 'https://mcp.example.com' } });
    jsonApiMocks.get.mockResolvedValue(saved);
    jsonApiMocks.update.mockResolvedValue(saved);
    let finishDiscovery!: () => void;
    clientMocks.post.mockImplementation(() => new Promise((resolve) => {
      finishDiscovery = () => resolve({ created: 1, updated: 0, deleted: 0, total: 1 });
    }));
    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await tabByText(view, 'Functions').trigger('click');
    await view.get('.tool-discover-button').trigger('click');
    await vi.waitFor(() => expect(clientMocks.post).toHaveBeenCalledOnce());
    await view.get<HTMLInputElement>('input.full').setValue('Draft during discovery');
    jsonApiMocks.get.mockResolvedValue(discoveredToolDocument());
    finishDiscovery();
    await flushPromises();
    expect(view.get<HTMLInputElement>('input.full').element.value).toBe('Draft during discovery');
    expect(view.getComponent(CrudHeader).props('dirty')).toBe(true);
    expect(view.findComponent(RemoteUpdateNotice).exists()).toBe(true);
  });

  it.each([false, true])('refreshes outlet discovery without overwriting a dirty draft (%s)', async (dirty) => {
    vi.useFakeTimers();
    const outletType = {
      ...toolTypes[0],
      type: 'outlet',
      functions_mode: 'stored',
      supports_discovery: true,
      default_config: { ...toolTypes[0]!.default_config, max_concurrency: 20 },
      config_schema: {
        ...toolTypes[0]!.config_schema,
        properties: {
          ...toolTypes[0]!.config_schema.properties,
          max_concurrency: { type: 'integer', title: 'Max concurrency' },
        },
      },
    };
    activeToolTypes = [outletType];
    const saved = editableToolDocument({ type: 'outlet', config: {} });
    jsonApiMocks.get.mockResolvedValue(saved);
    jsonApiMocks.update.mockResolvedValue(saved);
    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await flushPromises();
    await tabByText(view, 'General').trigger('click');
    view.getComponent(CrudHeader).vm.$emit('save');
    await flushPromises();
    expect(clientMocks.post).not.toHaveBeenCalled();
    expect(view.find('.tool-discovery-warning').exists()).toBe(true);
    if (dirty) await view.get<HTMLInputElement>('input.full').setValue('Outlet draft');
    jsonApiMocks.get.mockResolvedValue(discoveredToolDocument({ type: 'outlet', config: {} }));
    await vi.advanceTimersByTimeAsync(5_000);
    await flushPromises();
    if (dirty) {
      expect(view.get<HTMLInputElement>('input.full').element.value).toBe('Outlet draft');
      expect(view.findComponent(RemoteUpdateNotice).exists()).toBe(true);
    } else {
      expect(tabByText(view, 'Functions').text()).toBe('Functions (1)');
      expect(view.find('.tool-discovery-warning').exists()).toBe(false);
    }
    expect(clientMocks.post).not.toHaveBeenCalled();
    const concurrency = view.findAll('label').find((label) => label.text().includes('Max concurrency'))!;
    expect(concurrency.get<HTMLInputElement>('input').element.value).toBe('20');
  });

  it('loads the managed secrets count before opening the tool tab', async () => {
    activeToolTypes = [
      {
        ...toolTypes[0],
        type: 'ssh',
        title: 'SSH',
        config_schema: { type: 'object', properties: {} },
        secrets_schema: null,
        default_config: {},
      } as any,
    ];
    jsonApiMocks.get.mockResolvedValue(
      readonlyDocument('tool-instances', {
        name: 'Shared SSH tool',
        description: '',
        alias: 'shared_ssh',
        type: 'ssh',
        config: {},
        max_output_tokens: 20_000,
        rps_limit: null,
        secrets_present: [],
      })
    );

    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');

    await vi.waitFor(() => expect(tabByText(view, 'Secrets').text()).toBe('Secrets (2)'));
    expect(view.findComponent(ManagedSecretsSection).exists()).toBe(false);
  });

  it('persists a managed secret draft only from the tool save action', async () => {
    activeToolTypes = [
      {
        ...toolTypes[0],
        type: 'ssh',
        title: 'SSH',
        config_schema: { type: 'object', properties: {} },
        secrets_schema: null,
        default_config: {},
      } as any,
    ];
    const document = editableToolDocument({
      type: 'ssh',
      name: 'SSH tool',
      alias: 'ssh_tool',
      config: {},
      secrets_present: [],
    });
    jsonApiMocks.get.mockResolvedValue(document);
    jsonApiMocks.update.mockResolvedValue(document);
    clientMocks.patch.mockResolvedValue({
      secrets: [
        { id: 1, external_id: 'secret-1', name: 'Updated', description: '', env_name: 'FIRST' },
        { id: 2, external_id: 'secret-2', name: 'Second', description: '', env_name: 'SECOND' },
      ],
    });

    const view = await mountView(ToolInstanceEditView, '/catalogs/tools/27');
    await vi.waitFor(() => expect(tabByText(view, 'Secrets').text()).toBe('Secrets (2)'));
    await tabByText(view, 'Secrets').trigger('click');
    const section = view.getComponent(ManagedSecretsSection);
    section.vm.$emit('update:secrets', [
      {
        id: 1,
        external_id: 'secret-1',
        name: 'Updated',
        description: '',
        env_name: 'FIRST',
        value: 'replacement',
      },
      { id: 2, external_id: 'secret-2', name: 'Second', description: '', env_name: 'SECOND' },
    ]);
    await nextTick();

    expect(clientMocks.patch).not.toHaveBeenCalled();
    view.getComponent(CrudHeader).vm.$emit('save');
    await vi.waitFor(() => expect(clientMocks.patch).toHaveBeenCalledTimes(1));

    expect(clientMocks.patch).toHaveBeenCalledWith('/api/bff/tool-instances/27/secrets/1', {
      name: 'Updated',
      description: '',
      env_name: 'FIRST',
      value: 'replacement',
    });
  });

  it('switches knowledge block tabs while keeping its fields disabled', async () => {
    jsonApiMocks.get.mockResolvedValue(
      readonlyDocument('knowledge-blocks', {
        name: 'Shared block',
        version: '1',
        content: 'Read-only content',
        image: null,
        external_id: 'shared-block',
        token_count: 10,
      })
    );

    const view = await mountView(KnowledgeBlockEditView, '/catalogs/knowledge-blocks/27');
    await vi.waitFor(() => expect(view.findComponent(KnowledgeBlockTabsNav).exists()).toBe(true));

    const tabs = view.getComponent(KnowledgeBlockTabsNav);
    await vi.waitFor(() => expect(tabs.props('secretsCount')).toBe(2));
    expect(tabs.element.closest('fieldset[disabled]')).toBeNull();
    expect(view.getComponent(KnowledgeBlockMainFields).element.closest('fieldset[disabled]')).not.toBeNull();

    tabs.vm.$emit('update:modelValue', 'details');
    await nextTick();
    expect(view.findComponent(KnowledgeBlockDetailsSection).exists()).toBe(true);
  });
});
