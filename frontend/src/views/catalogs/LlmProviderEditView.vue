<template>
  <div class="stack">
    <CrudHeader
      title="LLM Provider"
      :dirty="headerDirty"
      :position="positionNumber"
      :total="totalCount"
      :navDisabled="navDisabled"
      :showDelete="!isNew && !sharedReadonly"
      :showDuplicate="!isNew"
      :loading="loading"
      :loadError="Boolean(loadError)"
      :saving="saving"
      :duplicating="duplicating"
      :deleting="deleting"
      :duplicated="duplicated"
      @save="save"
      @cancel="reset"
      @close="goList"
      @create="createNew"
      @prev="goPrev"
      @next="goNext"
      @delete="remove"
      @duplicate="duplicate"
    />

    <p v-if="loadError" class="error-text">{{ loadError }}</p>
    <RemoteUpdateNotice
      v-if="remoteUpdateAvailable"
      @reload="reloadRemoteDocument"
      @keep-editing="keepEditingRemoteDocument"
    />
    <div v-if="sharedReadonly" class="card share-banner">
      <strong>Shared with you.</strong> This provider is read-only. Duplicate it to create an editable copy.
    </div>
    <div v-if="providerTypesLoadError" class="card warning-banner">
      {{ providerTypesLoadError }}
    </div>
    <div v-if="currentProviderTypeMissing" class="card warning-banner">
      This provider type is not available in the current application build. Saving changes will fail until a
      supported type is selected.
    </div>

    <fieldset class="stack" :disabled="loading || busy || Boolean(loadError)">
      <div class="card stack">
        <fieldset class="stack" :disabled="sharedReadonly">
          <div v-if="formErrors.length" class="error-text">{{ formErrors.join(' ') }}</div>

          <label :class="{ 'field-error': errors.hasField('name') }">
            Name
            <input v-model="form.name" class="full" @input="errors.clearField('name')" />
            <div v-if="errors.hasField('name')" class="error-text">{{ errors.messageFor('name') }}</div>
          </label>
        </fieldset>

        <div class="tabs">
          <button
            class="tab"
            :class="{ active: providerTab === 'settings' }"
            type="button"
            @click="providerTab = 'settings'"
          >
            Settings
          </button>
          <button
            class="tab"
            :class="{ active: providerTab === 'credentials' }"
            type="button"
            @click="providerTab = 'credentials'"
          >
            Credentials
          </button>
        </div>

        <fieldset class="stack" :disabled="sharedReadonly">
          <div v-if="providerTab === 'settings'" class="stack">
          <label :class="{ 'field-error': errors.hasField('type') }">
            Type
            <select v-model="form.type" class="full" @change="errors.clearField('type')">
              <option
                v-for="providerType in providerTypeOptions"
                :key="providerType.type"
                :value="providerType.type"
                :disabled="providerType.missing"
              >
                {{ providerType.label }}
              </option>
            </select>
            <div v-if="errors.hasField('type')" class="error-text">{{ errors.messageFor('type') }}</div>
          </label>

          <label :class="{ 'field-error': errors.hasField('base_url') }">
            Base URL
            <EditableCombobox
              v-model="form.base_url"
              :options="baseUrlSuggestions"
              :option-hints="baseUrlHints"
              :placeholder="baseUrlPlaceholder"
              toggle-label="Show base URL options"
            />
            <div v-if="errors.hasField('base_url')" class="error-text">{{ errors.messageFor('base_url') }}</div>
          </label>

          <fieldset v-if="!sharedReadonly && (form.type !== 'demo' || form.header_rows.length)" class="stack header-editor" @input="errors.clearField('custom_headers')">
            <legend>{{ translate('Custom HTTP headers') }}</legend>
            <div class="muted">{{ translate('Leave the list empty to use the default headers. A matching name overrides the default, regardless of case.') }}</div>
            <div v-for="(row, index) in form.header_rows" :key="row.id" class="header-row">
              <input v-model="row.name" :aria-label="translate('Header {index} name', { index: index + 1 })"
                :placeholder="translate('Header name')" autocomplete="off" spellcheck="false" />
              <input v-model="row.value" :type="showHeaderValues ? 'text' : 'password'" :aria-label="translate('Header {index} value', { index: index + 1 })"
                :placeholder="translate('Header value')" autocomplete="new-password" spellcheck="false" />
              <button type="button" class="danger" @click="form.header_rows.splice(index, 1); errors.clearField('custom_headers')">
                {{ translate('Remove') }}
              </button>
            </div>
            <label v-if="form.header_rows.length" class="flex">
              <input v-model="showHeaderValues" type="checkbox" /> {{ translate('Show header values') }}
            </label>
            <button type="button" class="add-header" @click="form.header_rows.push(headerRow()); errors.clearField('custom_headers')">
              {{ translate('Add header') }}
            </button>
            <div v-if="errors.hasField('custom_headers')" class="error-text" role="alert">{{ translate(errors.messageFor('custom_headers')) }}</div>
          </fieldset>
        </div>

          <div v-else class="stack">
          <label :class="{ 'field-error': errors.hasField('auth_method') }">
            Auth method
            <select v-model="form.auth_method" class="full" @change="errors.clearField('auth_method')">
              <option v-for="opt in authMethodOptions" :key="opt.value" :value="opt.value">
                {{ translate(opt.label) }}
              </option>
            </select>
            <div v-if="errors.hasField('auth_method')" class="error-text">
              {{ errors.messageFor('auth_method') }}
            </div>
          </label>

          <label v-if="showsApiKeyCredential" :class="{ 'field-error': errors.hasField('api_key') }">
            API Key
            <div class="flex" style="justify-content: space-between; gap: 10px; align-items: baseline">
              <div class="muted" style="font-size: 0.85rem">
                Write-only. Stored on the server and not displayed once saved.
              </div>
              <span
                class="badge"
                :class="apiKeyPresent ? '' : 'muted'"
                :title="apiKeyPresent ? 'API key is set' : 'API key is not set'"
              >
                {{ apiKeyPresent ? 'set' : 'not set' }}
              </span>
            </div>
            <div class="flex" style="gap: 8px; align-items: center">
              <input
                v-model="form.api_key"
                type="password"
                class="full"
                autocomplete="new-password"
                placeholder="Stored on server"
                @input="
                  errors.clearField('api_key');
                  form.clearCredential = false;
                "
              />
              <button
                type="button"
                class="danger"
                :disabled="!apiKeyPresent || saving || loading"
                @click="resetCredentialDraft(true)"
                title="Remove the stored API key on the server."
              >
                Clear
              </button>
            </div>
            <div v-if="errors.hasField('api_key')" class="error-text">{{ errors.messageFor('api_key') }}</div>
            <div v-if="form.clearCredential" class="muted" style="margin-top: 6px">API key will be removed on save.</div>
          </label>

          <div v-if="showsAuthData" class="stack oauth-credential" :class="{ 'field-error': errors.hasField('auth_data') }">
            <div class="flex">
              <label :for="credentialId">{{ translate(isChatgpt ? 'IC Authenticator JSON' : 'Refresh token') }}</label>
              <span class="badge" :class="{ muted: !authDataPresent }"
                :title="translate(authDataPresent ? 'Credential is set' : 'Credential is not set')">
                {{ translate(authDataPresent ? 'set' : 'not set') }}
              </span>
            </div>
            <template v-if="isChatgpt">
              <div>{{ translate('In IC Authenticator, choose “Sign in with ChatGPT” and paste the one-line JSON here.') }}</div>
              <strong>{{ translate('Use this JSON for one provider only. Sign in again for each additional provider.') }}</strong>
            </template>
            <div v-else class="muted">{{ translate('Paste the refresh token from IC Authenticator or the CLI.') }}</div>
            <div class="flex credential-input">
              <input
                :id="credentialId"
                :key="form.auth_method"
                v-model="form.oauthInput"
                type="password"
                class="full"
                autocomplete="off"
                spellcheck="false"
                :placeholder="oauthPlaceholder"
                :aria-invalid="errors.hasField('auth_data')"
                @input="errors.clearField('auth_data'); form.clearCredential = false"
              />
              <button type="button" class="danger" :disabled="!authDataPresent || saving || loading"
                @click="resetCredentialDraft(true)" :title="translate('Remove the stored credential on the server.')">
                {{ translate('Clear') }}
              </button>
            </div>
            <div v-if="errors.hasField('auth_data')" class="error-text" role="alert">
              {{ translate(errors.messageFor('auth_data')) }}
            </div>
            <div class="muted">{{ translate(form.clearCredential ? 'Credential will be removed on save.' : 'Write-only. Stored on the server and not displayed once saved.') }}</div>
            <div v-if="isChatgpt && form.registrationJson" class="flex reconnect">
              <button type="button" @click="copyRegistration" aria-live="polite">
                {{ translate(registrationCopied ? 'Copied' : 'Copy for Reconnect') }}
              </button>
              <span class="muted">{{ translate('Optional: paste these two IDs into Reconnect in IC Authenticator before signing in again.') }}</span>
            </div>
            <div v-if="isChatgpt" class="flex oauth-links">
              <span>{{ translate('Base URL') }}: <code>https://api.openai.com/v1</code>
                {{ translate('or') }} <code>wss://api.openai.com/v1</code></span>
              <a href="https://chatgpt.com/settings/usage" target="_blank" rel="noopener noreferrer">{{ translate('ChatGPT usage') }}</a>
            </div>
          </div>
          </div>
        </fieldset>
      </div>
    </fieldset>
  </div>

</template>

<script setup lang="ts">
import { computed, onBeforeUnmount, ref, useId, watch } from 'vue';
import { useQuery } from '@tanstack/vue-query';
import { api } from '@/api/client';
import { translate } from '@/i18n';
import { copyTextWithFallback } from '@/utils/clipboard';
import CrudHeader from '@/components/CrudHeader.vue';
import RemoteUpdateNotice from '@/components/RemoteUpdateNotice.vue';
import EditableCombobox from '@/components/EditableCombobox.vue';
import { useCrudEditor } from '@/features/catalogs/model/useCrudEditor';
import { useEditorTabState } from '@/features/catalogs/model/useEditorUiState';
import { useUnsavedChangesGuard } from '@/features/catalogs/model/useUnsavedChangesGuard';
import { serverStateKeys } from '@/features/serverState/queryClient';
import type { JsonApiResource } from '@/api/jsonApi';

let headerRowId = 0;
function headerRow(name = '', value = '') {
  return { id: ++headerRowId, name, value };
}

type HeaderRow = ReturnType<typeof headerRow>;

function headerRowsError(rows: HeaderRow[]) {
  const seen = new Set<string>();
  for (const [i, row] of rows.entries()) {
    const index = i + 1;
    const name = row.name.trim();
    if (!name) return translate('Header {index}: name is required.', { index });
    if (!/^[!#$%&'*+.^_`|~A-Za-z0-9-]+$/.test(name)) {
      return translate('Header {index}: the name is invalid.', { index });
    }
    if (seen.has(name.toLowerCase())) return translate('Header {index}: the name is duplicated.', { index });
    if (/[\x00-\x1f\x7f-\x9f]/.test(row.value)) {
      return translate('Header {index}: the value contains invalid control characters.', { index });
    }
    seen.add(name.toLowerCase());
  }
  return null;
}

type ProviderForm = {
  header_rows: HeaderRow[];
  name: string;
  type: string;
  auth_method: string;
  base_url: string;
  api_key: string;
  oauthInput: string;
  clearCredential: boolean;
  registrationJson: string;
  credentials_present: string[];
  can_edit: boolean;
  shared_incoming: boolean;
  shared_outgoing: boolean;
};

type ProviderAuthMethodMetadata = {
  value: string;
  label: string;
  credential?: string | null;
  required?: boolean;
};

type ProviderTypeMetadata = {
  type: string;
  label: string;
  default_auth_method: string;
  auth_methods: ProviderAuthMethodMetadata[];
  base_url_options: string[];
  base_url_hints?: Record<string, string> | null;
  default_base_url?: string | null;
  supports_model_discovery: boolean;
  supports_hosted_web_search: boolean;
  selectable?: boolean;
  missing?: boolean;
};

type ProviderTypesResponse = {
  types: ProviderTypeMetadata[];
};

function registrationJson(value: unknown): string {
  if (!value || typeof value !== 'object') return '';
  const { ext_agent_host_id, client_id } = value as Record<string, unknown>;
  if (typeof ext_agent_host_id !== 'string' || !ext_agent_host_id.trim()) return '';
  if (typeof client_id !== 'string' || !client_id.trim()) return '';
  return JSON.stringify({ ext_agent_host_id, client_id });
}

function fromApi(resource: JsonApiResource): Partial<ProviderForm> {
  const attrs = (resource.attributes || {}) as Record<string, unknown>;
  const credentials_present = Array.isArray(attrs.credentials_present)
    ? attrs.credentials_present.map((item) => String(item || '').trim()).filter((item) => Boolean(item))
    : [];

  return {
    name: String(attrs.name || ''),
    type: String(attrs.type || 'openrouter_chat_completion'),
    auth_method: String(attrs.auth_method || 'api_key'),
    base_url: String(attrs.base_url || ''),
    api_key: '',
    registrationJson: attrs.can_edit === false ? '' : registrationJson(attrs.chatgpt_registration),
    header_rows: attrs.can_edit !== false && attrs.custom_headers && typeof attrs.custom_headers === 'object'
      ? Object.entries(attrs.custom_headers).flatMap(([name, value]) => typeof value === 'string' ? [headerRow(name, value)] : [])
      : [],
    credentials_present,
    can_edit: attrs.can_edit !== false,
    shared_incoming: Boolean(attrs.shared_incoming),
    shared_outgoing: Boolean(attrs.shared_outgoing),
  };
}

const credentialId = useId();
const providerTypesQuery = useQuery<ProviderTypeMetadata[]>({
  queryKey: serverStateKeys.reference('llm-provider-types', 'metadata'),
  queryFn: async ({ signal }) => {
    const payload = await api.get<ProviderTypesResponse>('/api/bff/llm-provider-types', { signal });
    return Array.isArray(payload.types) ? payload.types : [];
  },
});

const providerTypes = computed(() => providerTypesQuery.data.value ?? []);
const providerTypesLoaded = computed(() => providerTypesQuery.data.value !== undefined);
const providerTypesLoadError = computed(() => {
  if (providerTypesQuery.data.value || !providerTypesQuery.error.value) return '';
  return 'Provider type metadata could not be loaded.';
});

const editor = useCrudEditor<ProviderForm>({
  type: 'llm-providers',
  sensitiveAttribute: {
    name: 'auth_data',
    error: 'Could not save credentials. Check the data from IC Authenticator or the CLI and try again.',
  },
  basePath: '/api/ash/llm-providers',
  indexPath: '/catalogs/llm-providers',
  editPath: (id) => `/catalogs/llm-providers/${id}`,
  defaultForm: () => ({
    name: '',
    type: 'openrouter_chat_completion',
    auth_method: 'api_key',
    base_url: '',
    api_key: '',
    oauthInput: '',
    clearCredential: false,
    registrationJson: '',
    credentials_present: [],
    header_rows: [],
    can_edit: true,
    shared_incoming: false,
    shared_outgoing: false,
  }),
  fromApi,
  toAttributes: (form): Record<string, unknown> => {
    const attrs: Record<string, unknown> = {
      name: form.name,
      type: form.type,
      auth_method: form.auth_method,
      base_url: form.base_url || null,
    };
    if (JSON.stringify(form.header_rows) !== JSON.stringify(editor.base.value.header_rows)) {
      attrs.custom_headers = Object.fromEntries(form.header_rows.map(({ name, value }) => [name.trim(), value]));
    }
    if (showsApiKeyCredential.value) {
      if (form.api_key.trim()) attrs.api_key = form.api_key.trim();
      else if (form.clearCredential) attrs.api_key = null;
    } else if (showsAuthData.value) {
      if (authData.value) attrs.auth_data = authData.value;
      else if (form.clearCredential && authDataPresent.value) attrs.auth_data = null;
    }

    return attrs;
  },
  normalizeForDirty: (form) => ({
    name: form.name,
    type: form.type,
    auth_method: form.auth_method,
    base_url: form.base_url,
    header_rows: form.header_rows.map(({ name, value }) => [name, value]),
    api_key_set: Boolean(form.api_key.trim()),
    oauth_input_set: Boolean(form.oauthInput.trim()),
    clear_credential: form.clearCredential,
  }),
  duplicatePath: (id) => `/api/ash/llm-providers/${id}/duplicate`,
});

const showHeaderValues = ref(false);
watch(editor.idParam, () => { showHeaderValues.value = false; });
const form = editor.form;
const errors = editor.errors;
const formErrors = computed(() => errors.formErrors.value);
const isNew = editor.isNew;
const loaded = editor.loaded;
const loading = editor.loading;
const loadError = editor.loadError;
const remoteUpdateAvailable = editor.remoteUpdateAvailable;
const reloadRemoteDocument = editor.reloadRemoteDocument;
const keepEditingRemoteDocument = editor.keepEditingRemoteDocument;
const saving = editor.saving;
const duplicating = editor.duplicating;
const deleting = editor.deleting;
const duplicated = editor.duplicated;
const busy = editor.busy;
const dirty = editor.dirty;
useUnsavedChangesGuard(computed(() => dirty.value && !deleting.value));
const sharedReadonly = computed(() => !isNew.value && form.can_edit === false);
const headerDirty = computed(() => dirty.value && !loading.value && !loadError.value);
const providerTab = useEditorTabState<'settings' | 'credentials'>('llm-provider', 'settings');
const apiKeyPresent = computed(() => (form.credentials_present || []).includes('api_key'));
const authDataPresent = computed(() =>
  form.auth_method === editor.base.value.auth_method && form.credentials_present.includes('auth_data')
);

const registrationCopied = ref(false);
let copyTimer: number | undefined;
async function copyRegistration() {
  const copied = await copyTextWithFallback(form.registrationJson, {
    promptLabel: translate('Copy the registration JSON for Reconnect manually:'),
  });
  if (!copied) return;
  registrationCopied.value = true;
  window.clearTimeout(copyTimer);
  copyTimer = window.setTimeout(() => { registrationCopied.value = false; }, 1800);
}
onBeforeUnmount(() => window.clearTimeout(copyTimer));

const providerTypesByType = computed(() => {
  const map = new Map<string, ProviderTypeMetadata>();
  for (const providerType of providerTypes.value) {
    map.set(providerType.type, providerType);
  }
  return map;
});

const currentProviderType = computed(() => providerTypesByType.value.get(String(form.type || '').trim()) || null);
const currentProviderTypeMissing = computed(
  () => loaded.value && providerTypesLoaded.value && Boolean(form.type) && !currentProviderType.value
);
const providerTypeOptions = computed(() => {
  const type = String(form.type || '').trim();
  const options = providerTypes.value.filter(
    (providerType) => providerType.selectable !== false || providerType.type === type
  );

  if (type && !providerTypesByType.value.has(type)) {
    options.push({
      type,
      label: `${type} (unavailable)`,
      default_auth_method: String(form.auth_method || 'api_key'),
      auth_methods: fallbackAuthMethods(),
      base_url_options: [],
      default_base_url: null,
      supports_model_discovery: false,
      supports_hosted_web_search: false,
      missing: true,
    });
  }

  return options;
});

function fallbackAuthMethods(): ProviderAuthMethodMetadata[] {
  const method = String(form.auth_method || 'api_key').trim() || 'api_key';

  if (method === 'openai_oauth_refresh_token') {
    return [{ value: method, label: 'OpenAI OAuth (Codex)', credential: 'auth_data' }];
  }

  if (method === 'chatgpt_oauth') {
    return [{ value: method, label: 'Sign in with ChatGPT', credential: 'auth_data' }];
  }

  if (method === 'api_key') {
    return [{ value: method, label: 'API key', credential: 'api_key' }];
  }

  return [{ value: method, label: method, credential: null }];
}

const authMethodOptions = computed(() => currentProviderType.value?.auth_methods || fallbackAuthMethods());
const selectedAuthMethod = computed(() => authMethodOptions.value.find((method) => method.value === form.auth_method));
const showsApiKeyCredential = computed(() => selectedAuthMethod.value?.credential === 'api_key');
const isChatgpt = computed(() => form.auth_method === 'chatgpt_oauth');
const showsAuthData = computed(() =>
  selectedAuthMethod.value?.credential === 'auth_data' &&
  (isChatgpt.value || form.auth_method === 'openai_oauth_refresh_token')
);
const oauthPlaceholder = computed(() => {
  if (authDataPresent.value && !form.clearCredential) return translate('Leave blank to keep the stored value');
  return translate(isChatgpt.value ? 'Paste JSON' : 'Refresh token');
});
const authData = computed(() => {
  const input = form.oauthInput.trim();
  if (!input || !showsAuthData.value) return null;
  if (!isChatgpt.value) return { refresh_token: input };
  try {
    const parsed: unknown = JSON.parse(input);
    return parsed && typeof parsed === 'object' && !Array.isArray(parsed) ? parsed : null;
  } catch {
    // JSON parser diagnostics can contain fragments of the secret.
    return null;
  }
});

const baseUrlSuggestions = computed(() => currentProviderType.value?.base_url_options || []);
const baseUrlHints = computed(() => {
  const hints = currentProviderType.value?.base_url_hints;
  if (!hints) return undefined;
  return Object.fromEntries(Object.entries(hints).map(([url, hint]) => [url, translate(hint)]));
});
const baseUrlPlaceholder = computed(
  () => currentProviderType.value?.default_base_url || baseUrlSuggestions.value[0] || ''
);

watch(
  () => form.type,
  (type) => {
    const providerType = providerTypesByType.value.get(String(type || '').trim());
    if (!providerType) return;

    if (!providerType.auth_methods.some((method) => method.value === form.auth_method)) {
      form.auth_method = providerType.default_auth_method;
    }

    if (!form.base_url && providerType.default_base_url) {
      form.base_url = providerType.default_base_url;
    }
  }
);

watch(
  () => providerTypes.value,
  () => {
    if (dirty.value) return;
    const providerType = currentProviderType.value;
    if (!providerType) return;

    if (!providerType.auth_methods.some((method) => method.value === form.auth_method)) {
      form.auth_method = providerType.default_auth_method;
    }
  }
);

watch(
  () => form.base_url,
  () => {
    errors.clearField('base_url');
  }
);

watch(
  () => form.auth_method,
  () => {
    resetCredentialDraft();
    registrationCopied.value = false;
  }
);

function resetCredentialDraft(clear = false) {
  form.clearCredential = clear;
  form.api_key = '';
  form.oauthInput = '';
  errors.clearField('api_key');
  errors.clearField('auth_data');
}

const totalCount = editor.totalCount;
const positionNumber = editor.positionNumber;
const navDisabled = editor.navDisabled;
const goPrev = editor.goPrev;
const goNext = editor.goNext;

const save = async () => {
  if (busy.value) return;
  const headerError = headerRowsError(form.header_rows);
  if (headerError) {
    providerTab.value = 'settings';
    errors.setField('custom_headers', headerError);
    return;
  }
  if (showsAuthData.value && !authData.value && (form.oauthInput.trim() || !authDataPresent.value)) {
    providerTab.value = 'credentials';
    errors.setField('auth_data', isChatgpt.value
      ? 'Paste a valid JSON object from IC Authenticator.'
      : 'Enter a refresh token.');
    return;
  }
  const saved = await editor.save();
  if (!saved) {
    if (errors.hasField('auth_data') || errors.hasField('auth_method')) {
      providerTab.value = 'credentials';
    } else if (errors.hasField('custom_headers') || errors.hasField('base_url') || errors.hasField('type')) {
      providerTab.value = 'settings';
    }
    return;
  }
  showHeaderValues.value = false;
  await editor.reloadRemoteDocument();
};
const reset = () => {
  if (busy.value) return;
  showHeaderValues.value = false;
  editor.reset();
};
const remove = editor.remove;
const duplicate = editor.duplicate;
const createNew = editor.createNew;
const goList = editor.goList;
</script>

<style scoped>
.oauth-credential {
  font-size: 0.9rem;
}

.credential-input input { min-width: 0; }
.reconnect, .oauth-links { flex-wrap: wrap; }
.reconnect button { font-size: 0.85rem; padding: 4px 8px; }
.oauth-links { justify-content: space-between; overflow-wrap: anywhere; }
.oauth-links a { color: var(--color-primary); text-decoration: underline; }

.header-row {
  display: grid;
  grid-template-columns: minmax(0, 1fr) minmax(0, 1.5fr) auto;
  gap: 8px;
}

.add-header {
  align-self: flex-start;
  justify-self: start;
}

@media (max-width: 600px) {
  .header-row { grid-template-columns: 1fr; }
  .header-row > button { justify-self: start; }
}

.share-banner {
  display: flex;
  gap: 8px;
  align-items: center;
  border-color: var(--color-info-border);
  background: var(--color-info-bg);
}

.warning-banner {
  border-color: var(--color-warning-border);
  background: var(--color-warning-bg);
}
</style>
