<template>
  <StackToolbarTeleport>
    <div class="toolbar crud-toolbar fill">
      <strong class="crud-title">{{ title }}</strong>
      <div class="header-actions crud-actions toolbar-actions-right">
        <button
          v-if="dirty"
          class="icon-button icon-button--labeled crud-icon-button primary dirty"
          :class="{ 'crud-icon-button--busy': saving }"
          type="button"
          :disabled="busy"
          :aria-busy="saving ? 'true' : undefined"
          :aria-label="saveLabel"
          :title="saveLabel"
          @click="emitSave"
        >
          <span v-if="saving" class="crud-button-spinner" aria-hidden="true"></span>
          <SvgIcon v-else name="save" size="16" />
          <span class="icon-button__label">{{ saveLabel }}</span>
        </button>

        <button
          v-if="dirty"
          class="icon-button icon-button--labeled crud-icon-button"
          type="button"
          :disabled="busy"
          :aria-label="cancelLabel"
          :title="cancelLabel"
          @click="emitCancel"
        >
          <SvgIcon name="undo" size="16" />
          <span class="icon-button__label">{{ cancelLabel }}</span>
        </button>

        <div class="crud-action-group">
          <button
            class="icon-button icon-button--labeled crud-icon-button"
            type="button"
            :disabled="busy"
            :aria-label="createLabel"
            :title="createLabel"
            @click="emitCreate"
          >
            <SvgIcon name="plus" size="16" />
            <span class="icon-button__label">{{ createLabel }}</span>
          </button>
          <button
            v-if="showDuplicate"
            class="icon-button icon-button--labeled crud-icon-button"
            :class="{
              'crud-icon-button--busy': duplicating,
              'crud-icon-button--success': !duplicating && duplicated,
            }"
            type="button"
            :disabled="recordActionsDisabled"
            :aria-busy="duplicating ? 'true' : undefined"
            :aria-label="duplicateLabel"
            :title="duplicateLabel"
            @click="emitDuplicate"
          >
            <span v-if="duplicating" class="crud-button-spinner" aria-hidden="true"></span>
            <SvgIcon v-else-if="duplicated" name="check" size="16" />
            <SvgIcon v-else name="copy" size="16" />
            <span class="icon-button__label">{{ duplicateLabel }}</span>
          </button>
          <slot name="extra-actions" :busy="busy" :disabled="recordActionsDisabled"></slot>
          <button
            v-if="showDelete"
            class="icon-button icon-button--labeled crud-icon-button danger"
            :class="{ 'crud-icon-button--busy': deleting }"
            type="button"
            :disabled="recordActionsDisabled"
            :aria-busy="deleting ? 'true' : undefined"
            :aria-label="deleteLabel"
            :title="deleteLabel"
            @click="emitDelete"
          >
            <span v-if="deleting" class="crud-button-spinner" aria-hidden="true"></span>
            <SvgIcon v-else name="delete" size="16" />
            <span class="icon-button__label">{{ deleteLabel }}</span>
          </button>
        </div>

        <div class="crud-action-group crud-nav-actions">
          <button
            class="icon-button crud-icon-button nav-btn"
            type="button"
            :disabled="navDisabled || busy"
            @click="emitPrev"
            :aria-label="prevLabel"
            :title="prevLabel"
          >
            <SvgIcon name="chevron-left" size="16" />
          </button>
          <span v-if="position && total" class="muted inline-meta crud-record-position">{{ position }}/{{ total }}</span>
          <button
            class="icon-button crud-icon-button nav-btn"
            type="button"
            :disabled="navDisabled || busy"
            @click="emitNext"
            :aria-label="nextLabel"
            :title="nextLabel"
          >
            <SvgIcon name="chevron-right" size="16" />
          </button>
        </div>

        <button
          v-if="!dirty"
          class="icon-button icon-button--labeled crud-icon-button crud-close-button"
          type="button"
          :disabled="busy"
          :aria-label="closeLabel"
          :title="closeLabel"
          @click="emitClose"
        >
          <SvgIcon name="x" size="16" />
          <span class="icon-button__label">{{ closeLabel }}</span>
        </button>
      </div>
    </div>
  </StackToolbarTeleport>
</template>

<script setup lang="ts">
import { computed, onBeforeUnmount, onMounted } from 'vue';
import StackToolbarTeleport from '@/components/StackToolbarTeleport.vue';
import SvgIcon from '@/components/icons/SvgIcon.vue';
import { useStackLayer } from '@/features/stack/useStackLayer';
import { translate } from '@/i18n';

const props = defineProps<{
  title: string;
  dirty?: boolean;
  position?: number | string;
  total?: number | string;
  navDisabled?: boolean;
  showDelete?: boolean;
  saving?: boolean;
  duplicating?: boolean;
  deleting?: boolean;
  duplicated?: boolean;
  loading?: boolean;
  loadError?: boolean;
  showDuplicate?: boolean;
}>();

const emit = defineEmits(['create', 'save', 'delete', 'cancel', 'close', 'prev', 'next', 'duplicate']);
const layer = useStackLayer();

const busy = computed(() => Boolean(props.saving || props.duplicating || props.deleting));
const recordActionsDisabled = computed(() => busy.value || Boolean(props.loading || props.loadError));

const saveLabel = computed(() => translate(props.saving ? 'Saving…' : 'Save'));
const cancelLabel = computed(() => translate('Cancel'));
const createLabel = computed(() => translate('Create'));
const duplicateLabel = computed(() =>
  translate(props.duplicating ? 'Duplicating…' : props.duplicated ? 'Duplicated' : 'Duplicate')
);
const deleteLabel = computed(() => translate(props.deleting ? 'Deleting…' : 'Delete'));
const prevLabel = computed(() => translate('Previous'));
const nextLabel = computed(() => translate('Next'));
const closeLabel = computed(() => translate('Close'));

const isPrimarySaveShortcut = (event: KeyboardEvent) => {
  if (!(event.ctrlKey || event.metaKey) || event.altKey || event.shiftKey) return false;
  return event.code === 'KeyS' || event.key.toLowerCase() === 's';
};

const isVisibleElement = (element: HTMLElement) => {
  const style = window.getComputedStyle(element);
  if (style.display === 'none' || style.visibility === 'hidden') return false;
  return element.getClientRects().length > 0;
};

const hasOpenModal = () =>
  Array.from(document.querySelectorAll<HTMLElement>('[role="dialog"][aria-modal="true"]')).some(isVisibleElement);

const isEscapeFromNativeSelect = (event: KeyboardEvent) =>
  event.key === 'Escape' && event.target instanceof Element && Boolean(event.target.closest('select'));

const handleGlobalKeydown = (event: KeyboardEvent) => {
  if (
    !layer.active.value ||
    !layer.presented.value ||
    event.defaultPrevented ||
    event.isComposing
  ) {
    return;
  }

  const modalOpen = hasOpenModal();

  if (isPrimarySaveShortcut(event)) {
    event.preventDefault();
    if (!modalOpen && props.dirty && !busy.value) emitSave();
    return;
  }

  if (modalOpen || isEscapeFromNativeSelect(event)) return;

  if (event.key !== 'Escape') return;

  if (busy.value) return;

  event.preventDefault();
  if (props.dirty) emitCancel();
  else emitClose();
};

onMounted(() => {
  window.addEventListener('keydown', handleGlobalKeydown);
});

onBeforeUnmount(() => {
  window.removeEventListener('keydown', handleGlobalKeydown);
});

const emitCreate = () => {
  if (busy.value) return;
  emit('create');
};
const emitSave = () => {
  if (busy.value) return;
  emit('save');
};
const emitCancel = () => {
  if (busy.value) return;
  emit('cancel');
};
const emitClose = () => {
  if (busy.value) return;
  emit('close');
};
const emitDelete = () => {
  if (recordActionsDisabled.value) return;
  emit('delete');
};
const emitPrev = () => {
  if (props.navDisabled || busy.value) return;
  emit('prev');
};
const emitNext = () => {
  if (props.navDisabled || busy.value) return;
  emit('next');
};
const emitDuplicate = () => {
  if (recordActionsDisabled.value) return;
  emit('duplicate');
};
</script>
