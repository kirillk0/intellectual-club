<template>
  <form
    class="tag-inline-form"
    :class="{ 'tag-inline-form--error': Boolean(error) }"
    @submit.prevent="handleSubmit"
    @keydown.esc.stop.prevent="handleCancel"
  >
    <div
      v-if="contextValue"
      class="tag-inline-form__context"
      :title="contextTooltip"
      data-i18n-ignore
    >
      <SvgIcon
        v-if="contextIcon"
        :name="contextIcon"
        :size="12"
        class="tag-inline-form__context-icon"
      />
      <span v-else-if="resolvedContextPrefix" class="tag-inline-form__context-prefix">
        {{ resolvedContextPrefix }}
      </span>
      <span class="tag-inline-form__context-name">{{ contextValue }}</span>
    </div>

    <div class="tag-inline-form__row">
      <input
        ref="inputRef"
        :value="modelValue"
        type="text"
        class="tag-inline-form__input"
        :placeholder="resolvedPlaceholder"
        :aria-label="resolvedAriaLabel"
        :disabled="loading"
        @input="handleInput"
      />

      <div class="tag-inline-form__actions">
        <button
          type="submit"
          class="icon-button primary tag-inline-form__button tag-inline-form__submit"
          :class="{ 'tag-inline-form__submit--busy': loading }"
          :disabled="submitDisabled"
          :aria-busy="loading ? 'true' : undefined"
          :aria-label="submitLabel"
          :title="submitLabel"
        >
          <span v-if="loading" class="crud-button-spinner" aria-hidden="true"></span>
          <SvgIcon v-else name="check" :size="15" />
        </button>

        <button
          type="button"
          class="icon-button tag-inline-form__button tag-inline-form__cancel"
          :disabled="loading"
          :aria-label="cancelLabel"
          :title="cancelLabel"
          @click="handleCancel"
        >
          <SvgIcon name="x" :size="15" />
        </button>
      </div>
    </div>

    <label v-if="showParentSelect" class="tag-inline-form__parent">
      <span class="tag-inline-form__parent-label">{{ parentFieldLabel }}</span>
      <select
        :value="selectedParentValue"
        class="tag-inline-form__select"
        :disabled="loading"
        :aria-label="parentFieldLabel"
        :title="selectedParentTitle"
        data-i18n-ignore
        @change="handleParentChange"
      >
        <option value="">{{ noParentLabel }}</option>
        <option v-for="option in parentOptions" :key="option.id" :value="String(option.id)">
          {{ option.label }}
        </option>
      </select>
    </label>

    <p v-if="error" class="error-text tag-inline-form__error" role="alert">{{ error }}</p>
  </form>
</template>

<script setup lang="ts">
import { computed, onMounted, ref } from 'vue';
import SvgIcon from '@/components/icons/SvgIcon.vue';
import { translate as t } from '@/i18n';

export type TagParentOption = {
  id: number;
  label: string;
};

const props = withDefaults(
  defineProps<{
    modelValue: string;
    mode?: 'create' | 'edit';
    placeholder?: string;
    ariaLabel?: string;
    contextPrefix?: string | null;
    contextIcon?: string | null;
    contextValue?: string | null;
    showParentSelect?: boolean;
    parentId?: number | '';
    parentOptions?: TagParentOption[];
    loading?: boolean;
    error?: string | null;
  }>(),
  {
    mode: 'create',
    placeholder: 'New tag',
    ariaLabel: 'New tag',
    contextPrefix: null,
    contextIcon: null,
    contextValue: null,
    showParentSelect: false,
    parentId: '',
    parentOptions: () => [],
    loading: false,
    error: null,
  }
);

const emit = defineEmits<{
  (e: 'update:modelValue', value: string): void;
  (e: 'update:parentId', value: number | ''): void;
  (e: 'submit'): void;
  (e: 'cancel'): void;
}>();

const inputRef = ref<HTMLInputElement | null>(null);

const submitDisabled = computed(() => props.loading || !props.modelValue.trim());
const resolvedPlaceholder = computed(() => t(props.placeholder));
const resolvedAriaLabel = computed(() => t(props.ariaLabel));
const submitLabel = computed(() => {
  if (props.mode === 'edit') return t(props.loading ? 'Saving…' : 'Save');
  return t(props.loading ? 'Creating…' : 'Create');
});
const cancelLabel = computed(() => t('Cancel'));
const parentFieldLabel = computed(() => t('Parent'));
const noParentLabel = computed(() => t('None (root)'));

const resolvedContextPrefix = computed(() =>
  props.contextPrefix ? `${t(props.contextPrefix)}:` : ''
);
const contextTooltip = computed(() => {
  if (!props.contextValue) return '';
  if (props.mode === 'edit') return t('Edit: {name}', { name: props.contextValue });
  if (props.contextPrefix === 'Parent') return t('Parent: {name}', { name: props.contextValue });
  return props.contextValue;
});

const selectedParentValue = computed(() =>
  props.parentId === '' || props.parentId === null || props.parentId === undefined
    ? ''
    : String(props.parentId)
);

const selectedParentTitle = computed(() => {
  if (!selectedParentValue.value) return noParentLabel.value;
  const match = props.parentOptions.find((option) => String(option.id) === selectedParentValue.value);
  return match?.label || noParentLabel.value;
});

function handleInput(event: Event) {
  const value = event.target instanceof HTMLInputElement ? event.target.value : '';
  emit('update:modelValue', value);
}

function handleParentChange(event: Event) {
  const raw = event.target instanceof HTMLSelectElement ? event.target.value : '';
  if (!raw) {
    emit('update:parentId', '');
    return;
  }

  const parsed = Number(raw);
  emit('update:parentId', Number.isFinite(parsed) ? parsed : '');
}

function handleSubmit() {
  if (submitDisabled.value) return;
  emit('submit');
}

function handleCancel() {
  if (props.loading) return;
  emit('cancel');
}

function focus() {
  inputRef.value?.focus();
  inputRef.value?.select();
}

onMounted(() => {
  focus();
});

defineExpose({ focus });
</script>

<style scoped>
.tag-inline-form {
  display: grid;
  gap: 6px;
  flex: 0 0 auto;
  padding: 7px 8px;
  border: 1px solid var(--color-border);
  border-radius: 10px;
  background: var(--color-surface-subtle);
}

.tag-inline-form__context {
  display: flex;
  align-items: center;
  gap: 5px;
  min-width: 0;
  padding: 0 2px;
  font-size: 0.78rem;
  line-height: 1.25;
  color: var(--color-text-muted);
}

.tag-inline-form__context-icon {
  flex: 0 0 auto;
  color: var(--color-text-muted);
}

.tag-inline-form__context-prefix {
  flex: 0 0 auto;
}

.tag-inline-form__context-name {
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  font-weight: 600;
  color: var(--color-text);
}

.tag-inline-form__row {
  display: flex;
  align-items: center;
  gap: 6px;
  min-width: 0;
}

.tag-inline-form__input {
  flex: 1 1 auto;
  min-width: 0;
  width: 100%;
  height: 32px;
  padding: 0 8px;
  border-radius: 8px;
  font-size: 0.9rem;
  line-height: 1.2;
}

.tag-inline-form__input:focus,
.tag-inline-form__select:focus {
  outline: none;
  border-color: var(--color-focus);
  box-shadow: 0 0 0 2px color-mix(in srgb, var(--color-focus) 24%, transparent);
}

.tag-inline-form--error .tag-inline-form__input {
  border-color: var(--color-danger);
}

.tag-inline-form--error .tag-inline-form__input:focus {
  border-color: var(--color-danger);
  box-shadow: 0 0 0 2px color-mix(in srgb, var(--color-danger) 24%, transparent);
}

.tag-inline-form__actions {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  flex: 0 0 auto;
}

.tag-inline-form__button {
  width: 32px;
  min-width: 32px;
  height: 32px;
  padding: 0;
  border-radius: 8px;
  flex: 0 0 auto;
}

.tag-inline-form__submit {
  background: var(--color-primary);
  border-color: var(--color-primary);
  color: var(--color-primary-contrast);
}

.tag-inline-form__submit:hover:not(:disabled) {
  background: var(--color-primary-hover);
  border-color: var(--color-primary-hover);
}

.tag-inline-form__submit:disabled:not(.tag-inline-form__submit--busy) {
  background: var(--color-surface-muted);
  border-color: var(--color-border);
  color: var(--color-text-subtle);
  opacity: 0.7;
}

.tag-inline-form__submit--busy:disabled {
  opacity: 0.92;
  cursor: progress;
  background: var(--color-primary);
  border-color: var(--color-primary);
  color: var(--color-primary-contrast);
}

.tag-inline-form__cancel {
  background: var(--color-surface);
  border-color: var(--color-border-strong);
  color: var(--color-text-muted);
}

.tag-inline-form__cancel:hover:not(:disabled) {
  background: var(--color-surface-hover);
  color: var(--color-text);
}

.tag-inline-form__parent {
  display: flex;
  align-items: center;
  gap: 6px;
  min-width: 0;
  font-size: 0.78rem;
  color: var(--color-text-muted);
}

.tag-inline-form__parent-label {
  flex: 0 0 auto;
  padding-left: 2px;
}

.tag-inline-form__select {
  flex: 1 1 auto;
  min-width: 0;
  width: 100%;
  height: 30px;
  padding: 0 6px;
  border-radius: 8px;
  font-size: 0.82rem;
  line-height: 1.2;
  color: var(--color-text);
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}

.tag-inline-form__error {
  margin: 0;
  padding: 0 2px;
  font-size: 0.8rem;
  line-height: 1.3;
}
</style>
