import { computed, reactive, ref, watch, type Reactive } from 'vue';
import { useQuery } from '@tanstack/vue-query';
import { useRoute } from 'vue-router';
import { isHttpError } from '@/api/client';
import type { JsonApiResource, JsonApiSingleResponse } from '@/api/jsonApi';
import {
  fieldErrorsFromJsonApiErrors,
  getJsonApiErrors,
  jsonApiCreate,
  jsonApiDelete,
  jsonApiGet,
  jsonApiUpdate,
  toIntId,
} from '@/api/jsonApi';
import { useNavigationStack } from '@/features/stack/navigationStack';
import { useStackNavigation } from '@/features/stack/useStackNavigation';
import { appendRecordsetId, removeRecordsetId } from './recordsets';
import { useCrudRecordsetNavigation } from './useCrudRecordsetNavigation';
import { useFormErrors } from './useFormErrors';
import { useJsonDirtyCompare } from './useJsonDirtyCompare';
import { serverStateKeys, serverStateQueryClient } from '@/features/serverState/queryClient';

function deepClone<T>(value: T): T {
  return JSON.parse(JSON.stringify(value)) as T;
}

const RECENT_DUPLICATE_FEEDBACK_MS = 1800;

const recentDuplicate = ref<{ type: string; id: number } | null>(null);
let recentDuplicateTimer: number | null = null;

export function clearRecentCrudDuplicateFeedback() {
  if (recentDuplicateTimer !== null && typeof window !== 'undefined') {
    window.clearTimeout(recentDuplicateTimer);
  }
  recentDuplicateTimer = null;
  recentDuplicate.value = null;
}

function markRecentDuplicate(type: string, id: number) {
  clearRecentCrudDuplicateFeedback();
  recentDuplicate.value = { type, id };
  if (typeof window !== 'undefined') {
    recentDuplicateTimer = window.setTimeout(() => {
      recentDuplicateTimer = null;
      recentDuplicate.value = null;
    }, RECENT_DUPLICATE_FEEDBACK_MS);
  }
}

type QueryValue = string | number | boolean | null | undefined;
type CrudFormState<TForm extends Record<string, unknown>> = Reactive<TForm>;
type CrudDirtyForm<TForm extends Record<string, unknown>> = TForm | CrudFormState<TForm>;

export type CrudEditorLayerChange = {
  type: string;
  id: number;
  operation: 'upsert' | 'delete';
};

export type CrudEditorLayerResult = {
  changes: CrudEditorLayerChange[];
};

function pickQuery(query: Record<string, QueryValue>) {
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(query)) {
    if (v === null || v === undefined) continue;
    out[k] = String(v);
  }
  return out;
}

function pickLocationQueryValue(raw: unknown): string | undefined {
  if (Array.isArray(raw)) {
    const first = raw.find((item) => item !== null && item !== undefined);
    return first === null || first === undefined ? undefined : String(first);
  }
  if (raw === null || raw === undefined) return undefined;
  return String(raw);
}

export function useCrudEditor<TForm extends Record<string, unknown>>(options: {
  idParam?: string;
  type: string;
  basePath: string;
  indexPath: string;
  editPath: (id: number | 'new') => string;
  defaultForm: () => TForm;
  fromApi: (resource: JsonApiResource) => Partial<TForm>;
  toAttributes: (form: CrudFormState<TForm>) => Record<string, unknown>;
  sensitiveAttribute?: { name: string; error: string };
  normalizeForDirty?: (form: CrudDirtyForm<TForm>) => unknown;
  duplicatePath?: (id: number) => string;
  preserveQueryKeys?: string[];
  documentQuery?: (context: { mode: 'load' | 'save' | 'duplicate' }) => URLSearchParams | undefined;
  documentRefetchInterval?: (payload: JsonApiSingleResponse | undefined) => number | false;
  afterSave?: (payload: JsonApiSingleResponse) => Promise<void>;
  saveRelated?: (payload: JsonApiSingleResponse) => Promise<boolean>;
  onDocument?: (
    payload: JsonApiSingleResponse,
    context: { mode: 'load' | 'save' | 'duplicate' }
  ) => void;
}) {
  const route = useRoute();
  const stack = useNavigationStack();
  const stackNav = useStackNavigation();

  const idKey = options.idParam ?? 'id';

  const idParam = computed(() => route.params[idKey] as string | undefined);
  const isNew = computed(() => !idParam.value || idParam.value === 'new');
  const createdId = ref<number>();
  const isCreating = computed(() => isNew.value && createdId.value === undefined);

  const numericId = computed(() => {
    if (isNew.value) return undefined;
    const id = toIntId(idParam.value);
    return id ?? undefined;
  });

  const recordsetKey = computed(
    () => pickLocationQueryValue(route.query.recordsetKey) ?? pickLocationQueryValue(route.query.navKey)
  );
  const explicitReturnTo = computed(() => pickLocationQueryValue(route.query.returnTo) ?? null);
  const returnTo = computed(() => explicitReturnTo.value);

  const form = reactive<TForm>(options.defaultForm());
  const base = ref<TForm>(deepClone(options.defaultForm()));

  const loaded = ref(false);
  const loading = ref(false);
  const saving = ref(false);
  const deleting = ref(false);
  const duplicating = ref(false);
  const busy = computed(() => saving.value || deleting.value || duplicating.value);
  const duplicated = computed(
    () =>
      !duplicating.value &&
      recentDuplicate.value?.type === options.type &&
      recentDuplicate.value?.id === numericId.value
  );
  const loadError = ref<string | null>(null);
  const remoteUpdateAvailable = ref(false);
  const remoteDocument = ref<JsonApiSingleResponse | null>(null);
  const externalDirtySources: Array<() => boolean> = [];
  let canonicalFingerprint = '';
  let dismissedRemoteFingerprint = '';
  let sessionVersion = 0;

  const errors = useFormErrors();

  const dirty = useJsonDirtyCompare(
    () => (options.normalizeForDirty ? options.normalizeForDirty(form) : form),
    () => (options.normalizeForDirty ? options.normalizeForDirty(base.value) : base.value)
  );

  const hasDirtyDraft = () => dirty.value || externalDirtySources.some((source) => source());

  const registerDirtySource = (source: () => boolean) => {
    externalDirtySources.push(source);
    return () => {
      const index = externalDirtySources.indexOf(source);
      if (index >= 0) externalDirtySources.splice(index, 1);
    };
  };

  const recordLayerChange = (change: CrudEditorLayerChange) => {
    stackNav.updateLayerResult<CrudEditorLayerResult>((current) => ({
      changes: [
        ...(current?.changes || []).filter(
          (item) => item.type !== change.type || item.id !== change.id
        ),
        change,
      ],
    }));
  };

  const editorQuery = computed(() => {
    const query = pickQuery({
      recordsetKey: recordsetKey.value,
    });

    for (const key of options.preserveQueryKeys || []) {
      const value = pickLocationQueryValue(route.query[key]);
      if (value === undefined) continue;
      query[key] = value;
    }

    return query;
  });

  const navigateTo = (id: number) => {
    if (busy.value) return;
    clearRecentCrudDuplicateFeedback();
    if (stack.active.value) {
      return stackNav.replace({ path: options.editPath(id), query: editorQuery.value });
    }
    return stackNav.push({ path: options.editPath(id), query: editorQuery.value });
  };

  const { totalCount, positionNumber, navDisabled, goPrev, goNext } = useCrudRecordsetNavigation({
    recordsetKey,
    currentId: numericId,
    isNew,
    navigate: navigateTo,
  });

  const reset = () => {
    if (busy.value) return;
    clearRecentCrudDuplicateFeedback();
    Object.assign(form, deepClone(base.value));
    errors.clear();
  };

  const goList = () => {
    if (busy.value) return;
    clearRecentCrudDuplicateFeedback();
    if (stack.active.value) {
      stackNav.close();
      return;
    }
    return stackNav.push(returnTo.value || options.indexPath);
  };

  const createNew = () => {
    if (busy.value) return;
    clearRecentCrudDuplicateFeedback();
    return stackNav.replace({ path: options.editPath('new'), query: editorQuery.value });
  };

  const documentQuery = (mode: 'load' | 'save' | 'duplicate') => {
    const params = options.documentQuery?.({ mode });
    return params ? new URLSearchParams(params) : undefined;
  };

  const handleDocument = (payload: JsonApiSingleResponse, mode: 'load' | 'save' | 'duplicate') => {
    options.onDocument?.(payload, { mode });
  };

  const documentFingerprint = (payload: JsonApiSingleResponse) => JSON.stringify(payload);

  const detailQueryKey = computed(() =>
    serverStateKeys.detail(options.type, numericId.value ?? 'new', 'editor-document')
  );

  const detailQuery = useQuery<JsonApiSingleResponse>({
    queryKey: detailQueryKey,
    enabled: computed(() => numericId.value !== undefined && !deleting.value),
    refetchInterval: (query) => options.documentRefetchInterval?.(query.state.data) ?? false,
    queryFn: ({ queryKey, signal }) => {
      const requestedId = toIntId(String(queryKey[3] ?? ''));
      if (!requestedId) throw new Error('Invalid id.');
      return jsonApiGet(`${options.basePath}/${requestedId}`, documentQuery('load'), { signal });
    },
  });

  const applyCanonicalDocument = (
    payload: JsonApiSingleResponse,
    mode: 'load' | 'save' | 'duplicate'
  ) => {
    Object.assign(form, deepClone(options.defaultForm()), options.fromApi(payload.data));
    base.value = deepClone(form);
    handleDocument(payload, mode);
    canonicalFingerprint = documentFingerprint(payload);
    dismissedRemoteFingerprint = '';
    remoteDocument.value = null;
    remoteUpdateAvailable.value = false;
    loadError.value = null;
    loading.value = false;
    loaded.value = true;
  };

  const readCanonicalDocument = async (
    id: number,
    fallback: JsonApiSingleResponse
  ): Promise<JsonApiSingleResponse> => {
    try {
      const refreshed = await jsonApiGet(`${options.basePath}/${id}`, documentQuery('load'));
      return refreshed?.data && toIntId(refreshed.data.id) === id ? refreshed : fallback;
    } catch (error) {
      // The mutation already succeeded. Keep the mutation response as a fallback;
      // a later query refresh can still replace it with the complete document.
      console.warn('Failed to refresh the saved record.', error);
      return fallback;
    }
  };

  const refreshedUpdateDocument = (
    id: number,
    fallback: JsonApiSingleResponse
  ): JsonApiSingleResponse => {
    if (detailQuery.error.value) return fallback;
    const refreshed = detailQuery.data.value;
    return refreshed && toIntId(refreshed.data.id) === id ? refreshed : fallback;
  };

  const startSession = () => {
    sessionVersion += 1;
    createdId.value = undefined;
    if (
      recentDuplicate.value?.type === options.type &&
      recentDuplicate.value.id !== numericId.value
    ) {
      clearRecentCrudDuplicateFeedback();
    }
    errors.clear();
    loadError.value = null;
    remoteDocument.value = null;
    remoteUpdateAvailable.value = false;
    canonicalFingerprint = '';
    dismissedRemoteFingerprint = '';
    Object.assign(form, deepClone(options.defaultForm()));
    base.value = deepClone(options.defaultForm());

    if (isNew.value) {
      loading.value = false;
      loaded.value = true;
      return;
    }

    if (numericId.value === undefined) {
      loading.value = false;
      loaded.value = true;
      loadError.value = 'Invalid id.';
      return;
    }

    loading.value = true;
    loaded.value = false;
  };

  const applyQueryDocument = (payload: JsonApiSingleResponse | undefined) => {
    if (!payload || numericId.value === undefined) return;
    if (toIntId(payload.data.id) !== numericId.value) return;

    const nextFingerprint = documentFingerprint(payload);
    if (nextFingerprint === canonicalFingerprint) {
      loading.value = false;
      loaded.value = true;
      return;
    }

    if (!loaded.value || loading.value) {
      applyCanonicalDocument(payload, 'load');
      return;
    }

    if (busy.value) return;

    if (hasDirtyDraft()) {
      if (nextFingerprint === dismissedRemoteFingerprint) return;
      remoteDocument.value = payload;
      remoteUpdateAvailable.value = true;
      return;
    }

    applyCanonicalDocument(payload, 'load');
  };

  const load = async () => {
    startSession();
    if (numericId.value === undefined) return;
    await detailQuery.refetch({ cancelRefetch: true });
  };

  const reloadRemoteDocument = async () => {
    const pending = remoteDocument.value;
    if (pending) {
      applyCanonicalDocument(pending, 'load');
    }

    if (numericId.value !== undefined) {
      const result = await detailQuery.refetch({ cancelRefetch: true });
      if (result.data) applyCanonicalDocument(result.data, 'load');
    }
  };

  const keepEditingRemoteDocument = () => {
    if (remoteDocument.value) dismissedRemoteFingerprint = documentFingerprint(remoteDocument.value);
    remoteDocument.value = null;
    remoteUpdateAvailable.value = false;
  };

  watch(
    () => idParam.value,
    () => startSession(),
    { immediate: true }
  );

  watch(
    () => detailQuery.data.value,
    (payload) => {
      const observedSession = sessionVersion;
      queueMicrotask(() => {
        if (observedSession !== sessionVersion) return;
        applyQueryDocument(payload);
      });
    },
    { immediate: true }
  );

  watch(
    () => detailQuery.error.value,
    (error) => {
      if (!error || !loading.value) return;
      console.error(error);
      loadError.value = error instanceof Error ? error.message : 'Failed to load record.';
      loading.value = false;
      loaded.value = true;
    }
  );

  watch(
    () => dirty.value,
    (isDirty) => {
      if (isDirty && duplicated.value) clearRecentCrudDuplicateFeedback();
    }
  );

  const save = async () => {
    if (busy.value) return false;
    clearRecentCrudDuplicateFeedback();
    const writeSession = sessionVersion;
    const writeId = numericId.value ?? createdId.value;
    errors.clear();
    loadError.value = null;
    saving.value = true;

    let sensitive: typeof options.sensitiveAttribute;
    try {
      const attrs = options.toAttributes(form);
      if (options.sensitiveAttribute && attrs[options.sensitiveAttribute.name] != null) {
        sensitive = options.sensitiveAttribute;
      }
      // A server diagnostic can echo the submitted secret, including in the global banner.
      const requestOptions = sensitive ? [{ showErrorBanner: (error: unknown) => !isHttpError(error) }] : [];
      let savedDocument: JsonApiSingleResponse;

      if (isCreating.value) {
        const created = await jsonApiCreate(
          options.basePath,
          options.type,
          attrs,
          documentQuery('save'),
          ...requestOptions
        );
        if (sessionVersion !== writeSession) return false;
        if (options.afterSave) await options.afterSave(created);
        if (sessionVersion !== writeSession) return false;
        const newId = toIntId(created.data.id);
        const canonical = newId ? await readCanonicalDocument(newId, created) : created;
        if (sessionVersion !== writeSession) return false;
        if (newId) {
          serverStateQueryClient.setQueryData(
            serverStateKeys.detail(options.type, newId, 'editor-document'),
            canonical
          );
          recordLayerChange({ type: options.type, id: newId, operation: 'upsert' });
        }
        applyCanonicalDocument(canonical, 'save');
        // Keep the persisted identity if related drafts need another save attempt.
        createdId.value = newId ?? undefined;
        savedDocument = canonical;
      } else {
        if (writeId === undefined) return false;
        const updated = await jsonApiUpdate(
          options.basePath,
          options.type,
          writeId,
          attrs,
          documentQuery('save'),
          ...requestOptions
        );
        if (sessionVersion !== writeSession || (numericId.value ?? createdId.value) !== writeId) return false;
        if (options.afterSave) await options.afterSave(updated);
        if (sessionVersion !== writeSession || (numericId.value ?? createdId.value) !== writeId) return false;
        const canonical = refreshedUpdateDocument(writeId, updated);
        serverStateQueryClient.setQueryData(
          serverStateKeys.detail(options.type, writeId, 'editor-document'),
          canonical
        );
        applyCanonicalDocument(canonical, 'save');
        recordLayerChange({ type: options.type, id: writeId, operation: 'upsert' });
        savedDocument = canonical;
      }

      // Replacing an entity route remounts stacked editors and discards their drafts.
      if (options.saveRelated && !(await options.saveRelated(savedDocument))) return false;
      if (sessionVersion !== writeSession) return false;

      if (isNew.value && createdId.value !== undefined) {
        const newId = createdId.value;
        if (recordsetKey.value) appendRecordsetId(recordsetKey.value, newId);
        await stackNav.replace({ path: options.editPath(newId), query: editorQuery.value });
      }

      return true;
    } catch (error) {
      if (sensitive && isHttpError(error)) {
        const fields = Object.keys(fieldErrorsFromJsonApiErrors(getJsonApiErrors(error) ?? []));
        if (!fields.length) fields.push(sensitive.name);
        for (const path of fields) {
          const [field] = path.split('/');
          errors.setField(field, field === sensitive.name ? sensitive.error : 'Invalid value');
        }
        return false;
      }
      if (errors.setFromApiError(error)) return false;
      console.error(error);
      alert('Failed to save record.');
      return false;
    } finally {
      saving.value = false;
    }
  };

  const remove = async () => {
    if (busy.value || loading.value || loadError.value) return;
    if (isNew.value || numericId.value === undefined) return;
    if (!window.confirm('Delete this record?')) return;
    if (busy.value || loading.value || loadError.value) return;
    clearRecentCrudDuplicateFeedback();
    errors.clear();
    loadError.value = null;
    deleting.value = true;
    let deleteSucceeded = false;

    try {
      const id = numericId.value;
      await jsonApiDelete(options.basePath, id);
      deleteSucceeded = true;
      recordLayerChange({ type: options.type, id, operation: 'delete' });
      serverStateQueryClient.removeQueries({
        queryKey: serverStateKeys.detail(options.type, id, 'editor-document'),
        exact: true,
      });
      if (recordsetKey.value) removeRecordsetId(recordsetKey.value, id);
      if (stack.active.value) {
        stackNav.close();
      } else {
        await stackNav.replace(returnTo.value || options.indexPath);
      }
    } catch (error) {
      if (errors.setFromApiError(error)) return;
      console.error(error);
      alert('Failed to delete record.');
    } finally {
      if (!deleteSucceeded) deleting.value = false;
    }
  };

  const duplicate = async () => {
    if (busy.value || loading.value || loadError.value) return;
    if (isNew.value || numericId.value === undefined) return;
    if (!options.duplicatePath) {
      alert('Duplicate is not available for this record.');
      return;
    }
    clearRecentCrudDuplicateFeedback();
    duplicating.value = true;
    const duplicateSession = sessionVersion;
    const sourceId = numericId.value;
    errors.clear();
    loadError.value = null;

    try {
      const duplicatedResponse = await jsonApiCreate(
        options.duplicatePath(sourceId),
        options.type,
        {},
        documentQuery('duplicate')
      );
      if (sessionVersion !== duplicateSession || numericId.value !== sourceId) return;
      const newId = toIntId(duplicatedResponse.data?.id);
      const canonical = newId
        ? await readCanonicalDocument(newId, duplicatedResponse)
        : duplicatedResponse;
      if (sessionVersion !== duplicateSession || numericId.value !== sourceId) return;
      if (newId) {
        serverStateQueryClient.setQueryData(
          serverStateKeys.detail(options.type, newId, 'editor-document'),
          canonical
        );
        recordLayerChange({ type: options.type, id: newId, operation: 'upsert' });
      }
      applyCanonicalDocument(canonical, 'duplicate');

      if (newId) {
        if (recordsetKey.value) appendRecordsetId(recordsetKey.value, newId);
        markRecentDuplicate(options.type, newId);
        await stackNav.replace({ path: options.editPath(newId), query: editorQuery.value });
      }
    } catch (error) {
      clearRecentCrudDuplicateFeedback();
      if (errors.setFromApiError(error)) return;
      console.error(error);
      alert('Failed to duplicate record.');
    } finally {
      duplicating.value = false;
    }
  };

  return {
    form,
    base,
    loaded,
    loading,
    loadError,
    remoteUpdateAvailable,
    saving,
    deleting,
    duplicating,
    busy,
    duplicated,
    errors,
    dirty,
    registerDirtySource,
    idParam,
    isNew,
    isCreating,
    numericId,
    recordsetKey,
    returnTo,
    editorQuery,
    totalCount,
    positionNumber,
    navDisabled,
    goPrev,
    goNext,
    load,
    reloadRemoteDocument,
    keepEditingRemoteDocument,
    reset,
    save,
    remove,
    duplicate,
    goList,
    createNew,
  };
}
