import { flushPromises, mount, type VueWrapper } from '@vue/test-utils';
import { VueQueryPlugin } from '@tanstack/vue-query';
import { defineComponent, h, nextTick, ref } from 'vue';
import { createMemoryHistory, createRouter } from 'vue-router';

const jsonApiMocks = vi.hoisted(() => ({
  get: vi.fn(),
  create: vi.fn(),
  update: vi.fn(),
  remove: vi.fn(),
}));

vi.mock('@/api/jsonApi', async () => {
  const actual = await vi.importActual<typeof import('@/api/jsonApi')>('@/api/jsonApi');
  return {
    ...actual,
    jsonApiGet: jsonApiMocks.get,
    jsonApiCreate: jsonApiMocks.create,
    jsonApiUpdate: jsonApiMocks.update,
    jsonApiDelete: jsonApiMocks.remove,
  };
});

import type { JsonApiSingleResponse } from '@/api/jsonApi';
import { HttpError } from '@/api/client';
import {
  clearRecentCrudDuplicateFeedback,
  useCrudEditor,
} from '@/features/catalogs/model/useCrudEditor';
import { setPreferredLocale, translate } from '@/i18n';
import { useNavigationStack } from '@/features/stack/navigationStack';
import {
  SERVER_STATE_QUERY_ROOT,
  serverStateKeys,
  serverStateQueryClient,
} from '@/features/serverState/queryClient';

type TestForm = {
  name: string;
};

function document(id: number, name: string): JsonApiSingleResponse {
  return {
    data: {
      id: String(id),
      type: 'test-items',
      attributes: { name },
    },
  };
}

function useTestEditor() {
  return useCrudEditor<TestForm>({
    type: 'test-items',
    basePath: '/api/test-items',
    indexPath: '/items',
    editPath: (id) => `/items/${id}`,
    duplicatePath: (id) => `/api/test-items/${id}/duplicate`,
    defaultForm: () => ({ name: '' }),
    fromApi: (resource) => ({ name: String(resource.attributes?.name || '') }),
    toAttributes: (form) => ({ name: form.name }),
  });
}

type TestEditor = ReturnType<typeof useTestEditor>;

let activeWrapper: VueWrapper | null = null;

async function mountEditor(path = '/items/1', stackedFrom?: string) {
  serverStateQueryClient.clear();
  const stack = useNavigationStack();
  stack.reset();

  const router = createRouter({
    history: createMemoryHistory(),
    routes: [
      { path: '/items', component: { template: '<div />' } },
      { path: '/items/:id', component: { template: '<div />' } },
    ],
  });
  if (stackedFrom) {
    await router.push(stackedFrom);
    await router.isReady();
    const parentRoute = router.currentRoute.value;
    stack.markPendingPush(0);
    await router.push(path);
    stack.commitPendingPush(parentRoute);
  } else {
    await router.push(path);
    await router.isReady();
  }

  let editor!: TestEditor;
  const Harness = defineComponent({
    setup() {
      editor = useTestEditor();
      return () => h('div');
    },
  });

  activeWrapper = mount(Harness, {
    global: {
      plugins: [router, [VueQueryPlugin, { queryClient: serverStateQueryClient }]],
    },
  });

  return { editor, router };
}

describe('useCrudEditor canonical documents', () => {
  beforeEach(() => {
    clearRecentCrudDuplicateFeedback();
    jsonApiMocks.get.mockReset();
    jsonApiMocks.create.mockReset();
    jsonApiMocks.update.mockReset();
    jsonApiMocks.remove.mockReset();
  });

  afterEach(() => {
    clearRecentCrudDuplicateFeedback();
    vi.useRealTimers();
    activeWrapper?.unmount();
    activeWrapper = null;
    serverStateQueryClient.clear();
    useNavigationStack().reset();
  });

  it('does not let a late response for id 1 overwrite the form for id 2', async () => {
    const pending: Array<{
      id: number;
      signal?: AbortSignal;
      resolve: (payload: JsonApiSingleResponse) => void;
    }> = [];
    jsonApiMocks.get.mockImplementation(
      (path: string, _params?: URLSearchParams, options?: { signal?: AbortSignal }) =>
        new Promise<JsonApiSingleResponse>((resolve) => {
          const id = Number(path.split('/').at(-1));
          pending.push({ id, signal: options?.signal, resolve });
        })
    );

    const { editor, router } = await mountEditor();
    await vi.waitFor(() => expect(pending.map((request) => request.id)).toEqual([1]));

    await router.replace('/items/2');
    await vi.waitFor(() => expect(pending.map((request) => request.id)).toEqual([1, 2]));
    expect(pending[0]?.signal?.aborted).toBe(true);

    pending[1]?.resolve(document(2, 'Second'));
    await flushPromises();
    expect(editor.numericId.value).toBe(2);
    expect(editor.form.name).toBe('Second');

    pending[0]?.resolve(document(1, 'First, but late'));
    await flushPromises();
    expect(editor.numericId.value).toBe(2);
    expect(editor.form.name).toBe('Second');
  });

  it('replaces a stacked editor when creating a record so close returns to the list', async () => {
    jsonApiMocks.get.mockResolvedValue(document(1, 'Initial'));
    const { editor, router } = await mountEditor('/items/1', '/items');
    await vi.waitFor(() => expect(editor.loaded.value).toBe(true));
    const stack = useNavigationStack();
    expect(stack.top.value?.route.fullPath).toBe('/items');

    await editor.createNew();
    expect(router.currentRoute.value.fullPath).toBe('/items/new');
    expect(stack.stack.value).toHaveLength(1);
    expect(stack.pendingPush.value).toBeNull();

    editor.goList();
    await vi.waitFor(() => expect(router.currentRoute.value.fullPath).toBe('/items'));
  });

  it('applies a cached document after the parent setup has initialized its document handlers', async () => {
    serverStateQueryClient.clear();
    useNavigationStack().reset();
    serverStateQueryClient.setQueryData(
      serverStateKeys.detail('test-items', 1, 'editor-document'),
      document(1, 'Cached')
    );
    jsonApiMocks.get.mockResolvedValue(document(1, 'Cached'));

    const router = createRouter({
      history: createMemoryHistory(),
      routes: [{ path: '/items/:id', component: { template: '<div />' } }],
    });
    await router.push('/items/1');
    await router.isReady();

    let documentHandlerCalled = false;
    const Harness = defineComponent({
      setup() {
        useCrudEditor<TestForm>({
          type: 'test-items',
          basePath: '/api/test-items',
          indexPath: '/items',
          editPath: (id) => `/items/${id}`,
          defaultForm: () => ({ name: '' }),
          fromApi: (resource) => ({ name: String(resource.attributes?.name || '') }),
          toAttributes: (form) => ({ name: form.name }),
          onDocument: () => {
            lateSetupDependency.value = true;
            documentHandlerCalled = true;
          },
        });
        const lateSetupDependency = ref(false);
        return () => h('div', String(lateSetupDependency.value));
      },
    });

    activeWrapper = mount(Harness, {
      global: {
        plugins: [router, [VueQueryPlugin, { queryClient: serverStateQueryClient }]],
      },
    });

    await flushPromises();
    expect(documentHandlerCalled).toBe(true);
    expect(activeWrapper.text()).toBe('true');
  });

  it('rebases a clean form when its canonical cache document changes', async () => {
    jsonApiMocks.get.mockResolvedValue(document(1, 'Initial'));
    const { editor } = await mountEditor();
    await vi.waitFor(() => expect(editor.loaded.value).toBe(true));

    serverStateQueryClient.setQueryData(
      serverStateKeys.detail('test-items', 1, 'editor-document'),
      document(1, 'Updated remotely')
    );
    await flushPromises();

    expect(editor.form.name).toBe('Updated remotely');
    expect(editor.base.value.name).toBe('Updated remotely');
    expect(editor.dirty.value).toBe(false);
    expect(editor.remoteUpdateAvailable.value).toBe(false);
  });

  it('keeps a dirty draft, reports a remote update, and reloads the server version', async () => {
    const initial = document(1, 'Initial');
    const remote = document(1, 'Updated remotely');
    jsonApiMocks.get.mockResolvedValue(initial);
    const { editor } = await mountEditor();
    await vi.waitFor(() => expect(editor.loaded.value).toBe(true));

    editor.form.name = 'Local draft';
    await nextTick();
    expect(editor.dirty.value).toBe(true);

    serverStateQueryClient.setQueryData(
      serverStateKeys.detail('test-items', 1, 'editor-document'),
      remote
    );
    await flushPromises();

    expect(editor.form.name).toBe('Local draft');
    expect(editor.base.value.name).toBe('Initial');
    expect(editor.remoteUpdateAvailable.value).toBe(true);

    jsonApiMocks.get.mockResolvedValue(remote);
    await editor.reloadRemoteDocument();
    await flushPromises();

    expect(editor.form.name).toBe('Updated remotely');
    expect(editor.base.value.name).toBe('Updated remotely');
    expect(editor.dirty.value).toBe(false);
    expect(editor.remoteUpdateAvailable.value).toBe(false);
  });

  it('keeps the complete refreshed document as canonical after saving', async () => {
    const initial = document(1, 'Initial');
    const refreshed = {
      ...document(1, 'Saved'),
      meta: { server_revision: 2 },
    };
    const mutationResponse = document(1, 'Saved');
    jsonApiMocks.get.mockResolvedValue(initial);
    jsonApiMocks.update.mockImplementation(async () => {
      serverStateQueryClient.setQueryData(
        serverStateKeys.detail('test-items', 1, 'editor-document'),
        refreshed
      );
      await flushPromises();
      return mutationResponse;
    });

    const { editor } = await mountEditor();
    await vi.waitFor(() => expect(editor.loaded.value).toBe(true));
    const externalDirty = ref(true);
    editor.registerDirtySource(() => externalDirty.value);
    editor.form.name = 'Saved';

    await expect(editor.save()).resolves.toBe(true);
    await flushPromises();

    expect(editor.form.name).toBe('Saved');
    expect(editor.dirty.value).toBe(false);
    expect(editor.remoteUpdateAvailable.value).toBe(false);

    serverStateQueryClient.setQueryData(
      serverStateKeys.detail('test-items', 1, 'editor-document'),
      refreshed
    );
    await flushPromises();

    expect(editor.remoteUpdateAvailable.value).toBe(false);
  });

  it('shows deletion error details, keeps the record open and allows retrying', async () => {
    jsonApiMocks.get.mockResolvedValue(document(1, 'Initial'));
    const detail = 'Cannot delete provider. It is used by configurations: #42 — model (Main)';
    jsonApiMocks.remove.mockRejectedValueOnce(new HttpError({
      status: 400,
      statusText: 'Bad Request',
      bodyText: '',
      bodyJson: { errors: [{ detail }] },
    }));
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    const alert = vi.spyOn(window, 'alert').mockImplementation(() => {});

    const { editor, router } = await mountEditor();
    await vi.waitFor(() => expect(editor.loaded.value).toBe(true));

    await editor.remove();

    expect(editor.errors.formErrors.value).toEqual([detail]);
    expect(editor.deleting.value).toBe(false);
    expect(editor.form.name).toBe('Initial');
    expect(router.currentRoute.value.path).toBe('/items/1');
    expect(alert).not.toHaveBeenCalled();

    setPreferredLocale('ru');
    try {
      expect(translate(detail)).toBe(
        'Нельзя удалить провайдера. Он используется в конфигурациях: #42 — model (Main)'
      );
    } finally {
      setPreferredLocale(null);
    }

    await editor.remove();

    expect(jsonApiMocks.remove).toHaveBeenCalledTimes(2);
    expect(editor.errors.formErrors.value).toEqual([]);
    expect(router.currentRoute.value.path).toBe('/items');
  });

  it('disables the deleted detail before broad invalidation can refetch it', async () => {
    jsonApiMocks.get.mockResolvedValue(document(1, 'Initial'));
    let completeDelete!: () => void;
    jsonApiMocks.remove.mockImplementation(
      () => new Promise<void>((resolve) => {
        completeDelete = resolve;
      })
    );
    vi.spyOn(window, 'confirm').mockReturnValue(true);

    const { editor } = await mountEditor();
    await vi.waitFor(() => expect(editor.loaded.value).toBe(true));
    jsonApiMocks.get.mockClear();

    const removing = editor.remove();
    await vi.waitFor(() => expect(editor.deleting.value).toBe(true));
    await serverStateQueryClient.invalidateQueries({
      queryKey: SERVER_STATE_QUERY_ROOT,
      refetchType: 'active',
    });

    expect(jsonApiMocks.get).not.toHaveBeenCalled();

    completeDelete();
    await removing;
    expect(editor.deleting.value).toBe(true);
  });

  it('prevents concurrent actions while duplicating and exposes completion feedback on the new copy', async () => {
    vi.useFakeTimers();
    const original = document(1, 'Original');
    const copy = document(2, 'Original (copy)');
    let resolveDuplicate!: (payload: JsonApiSingleResponse) => void;
    jsonApiMocks.get.mockImplementation(async (path: string) =>
      path.endsWith('/2') ? copy : original
    );
    jsonApiMocks.create.mockImplementation(
      () =>
        new Promise<JsonApiSingleResponse>((resolve) => {
          resolveDuplicate = resolve;
        })
    );
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);

    const { editor, router } = await mountEditor('/items/1');
    await vi.waitFor(() => expect(editor.loaded.value).toBe(true));

    const firstDuplicate = editor.duplicate();
    expect(editor.duplicating.value).toBe(true);
    expect(editor.busy.value).toBe(true);
    expect(editor.duplicated.value).toBe(false);

    // Repeated duplicate clicks and conflicting actions are ignored while in flight.
    await editor.duplicate();
    await expect(editor.save()).resolves.toBe(false);
    await editor.remove();
    editor.createNew();
    editor.goList();
    expect(jsonApiMocks.create).toHaveBeenCalledTimes(1);
    expect(jsonApiMocks.update).not.toHaveBeenCalled();
    expect(confirm).not.toHaveBeenCalled();
    expect(router.currentRoute.value.path).toBe('/items/1');

    resolveDuplicate(copy);
    await firstDuplicate;
    await flushPromises();

    expect(editor.duplicating.value).toBe(false);
    expect(editor.busy.value).toBe(false);
    expect(router.currentRoute.value.path).toBe('/items/2');
    expect(editor.form.name).toBe('Original (copy)');
    expect(editor.duplicated.value).toBe(true);

    // Feedback clears automatically after the confirmation window.
    vi.advanceTimersByTime(1800);
    expect(editor.duplicated.value).toBe(false);
  });

  it('clears duplicate feedback when editing the copy and resets busy state on duplicate failure', async () => {
    const original = document(1, 'Original');
    const copy = document(2, 'Original (copy)');
    jsonApiMocks.get.mockImplementation(async (path: string) =>
      path.endsWith('/2') ? copy : original
    );
    jsonApiMocks.create.mockRejectedValueOnce(new Error('Network timeout'));
    const alert = vi.spyOn(window, 'alert').mockImplementation(() => {});
    vi.spyOn(console, 'error').mockImplementation(() => {});

    const { editor, router } = await mountEditor('/items/1');
    await vi.waitFor(() => expect(editor.loaded.value).toBe(true));

    await editor.duplicate();
    expect(editor.duplicating.value).toBe(false);
    expect(editor.duplicated.value).toBe(false);
    expect(router.currentRoute.value.path).toBe('/items/1');
    expect(alert).toHaveBeenCalledWith('Failed to duplicate record.');

    jsonApiMocks.create.mockResolvedValueOnce(copy);
    await editor.duplicate();
    await flushPromises();
    expect(editor.duplicated.value).toBe(true);

    editor.form.name = 'Edited copy';
    await nextTick();
    expect(editor.duplicated.value).toBe(false);
  });
});
