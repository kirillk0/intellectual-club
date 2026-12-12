<template>
  <section class="card stack app-tokens">
    <h3>App tokens</h3>
    <p class="muted">Each token grants your full API permissions until you revoke it. Use a separate token for each app.</p>

    <div v-if="issued" class="stack" role="status">
      <strong>Copy this token now. You won’t be able to see it again.</strong>
      <code>{{ issued.token }}</code>
      <div class="flex">
        <button type="button" class="primary" @click="copyToken">{{ copied ? 'Copied' : 'Copy' }}</button>
        <button type="button" @click="dismiss">Done</button>
      </div>
    </div>
    <form v-else class="flex" @submit.prevent="createToken">
      <label>
        Token name
        <input v-model="name" class="full" maxlength="80" required autocomplete="off" :disabled="busy" />
      </label>
      <button class="primary" type="submit" :disabled="busy || !name.trim()">
        {{ creating ? 'Creating…' : 'Create token' }}
      </button>
    </form>
    <p v-if="error" role="alert" class="error-text">{{ error }}</p>

    <p v-if="isPending" class="muted">Loading…</p>
    <div v-else-if="isError" class="flex">
      <span class="error-text">Failed to load app tokens.</span>
      <button type="button" @click="refetch()">Retry</button>
    </div>
    <p v-else-if="!tokens?.length" class="muted">No active app tokens.</p>
    <div v-for="token in tokens" :key="token.id" class="flex token-row">
      <div>
        <strong data-i18n-ignore>{{ token.name }}</strong>
        <div class="hint">
          <span>Created:</span> <time :datetime="token.created_at">{{ new Date(token.created_at).toLocaleString(effectiveLocale) }}</time>
        </div>
      </div>
      <button type="button" class="danger" :disabled="busy" @click="revoke(token)">Revoke</button>
    </div>
  </section>
</template>

<script setup lang="ts">
import { useQuery } from '@tanstack/vue-query';
import { computed, onMounted, onUnmounted, ref, watch } from 'vue';
import { api, isHttpError } from '@/api/client';
import { serverStateKeys } from '@/features/serverState/queryClient';
import { useStackLayer } from '@/features/stack/useStackLayer';
import { effectiveLocale, translate } from '@/i18n';
import { copyTextWithFallback } from '@/utils/clipboard';

type AppToken = { id: string; name: string; created_at: string };
const path = '/api/bff/me/app-tokens';
const { data: tokens, isPending, isError, refetch } = useQuery({
  queryKey: serverStateKeys.collection('app-tokens'),
  queryFn: async ({ signal }) => (await api.get<{ app_tokens: AppToken[] }>(path, { signal })).app_tokens,
});

const { active } = useStackLayer();
const name = ref('');
const creating = ref(false);
const revoking = ref(false);
const busy = computed(() => creating.value || revoking.value);
const error = ref('');
const issued = ref<{ id: string; token: string } | null>(null);
const copied = ref(false);

function dismiss() {
  issued.value = null;
  copied.value = false;
}

watch(active, (visible) => { if (!visible) dismiss(); });
onMounted(() => window.addEventListener('pagehide', dismiss));
onUnmounted(() => window.removeEventListener('pagehide', dismiss));

async function copyToken() {
  const current = issued.value;
  if (!current) return;
  const success = await copyTextWithFallback(current.token, { promptLabel: translate('Copy the app token manually:') });
  if (current === issued.value) copied.value = success;
}

async function createToken() {
  if (busy.value || !name.value.trim() || issued.value) return;
  creating.value = true;
  error.value = '';
  try {
    // Keep the one-time secret out of the query cache, including the mutation cache.
    const result = await api.post<{ app_token: AppToken; token: string }>(
      path, { name: name.value.trim() }, { invalidateServerState: false, showErrorBanner: false }
    );
    if (active.value) issued.value = { id: result.app_token.id, token: result.token };
    name.value = '';
  } catch (cause) {
    error.value = isHttpError(cause) && cause.status === 422
      ? 'Enter a token name of 1 to 80 characters.'
      : 'Failed to create the token.';
  } finally {
    creating.value = false;
    void refetch();
  }
}

async function revoke(token: AppToken) {
  if (busy.value || !window.confirm(translate('Revoke the token “{name}”? Apps using it will lose access.', { name: token.name }))) return;
  revoking.value = true;
  error.value = '';
  try {
    await api.del(`${path}/${token.id}`, { invalidateServerState: false, showErrorBanner: false });
  } catch (cause) {
    if (!isHttpError(cause) || cause.status !== 404) {
      error.value = 'Failed to revoke the token.';
      return;
    }
  } finally {
    revoking.value = false;
    void refetch();
  }
  if (issued.value?.id === token.id) dismiss();
}
</script>

<style scoped>
.app-tokens :is(h3, p) { margin: 0; }
form { align-items: end; flex-wrap: wrap; }
label { flex: 1 1 12rem; min-width: 0; }
code { overflow-wrap: anywhere; user-select: all; }
.token-row { justify-content: space-between; overflow-wrap: anywhere; }
</style>
