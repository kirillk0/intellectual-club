<template>
  <article class="row chat-list-row" :class="rowToneClass" @contextmenu="handleContextMenu">
    <div class="chat-list-row__content">
      <RouterLink custom :to="to" v-slot="{ href, navigate }">
        <a ref="primaryLinkRef" class="chat-list-row__primary" :href="href" @click="handleClick($event, navigate)">
          <div class="chat-result-main">
            <div class="chat-result-title">
              <span v-if="readState?.is_unread" class="chat-unread-dot" :title="t('Unread')" :aria-label="t('Unread')"></span>

              <span class="chat-result-name">{{ title }}</span>
              <span v-if="configLabel" class="chat-result-config">({{ configLabel }})</span>
            </div>
            <div class="chat-result-meta">
              <div class="muted">{{ metaText }}</div>
              <ChatGenerationStateIndicator :state="generationState" />
            </div>
            <div v-if="readState?.is_snoozed" class="chat-snoozed" :title="snoozeLabel" :aria-label="snoozeLabel" role="status">
              <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" aria-hidden="true"><circle cx="12" cy="12" r="9" /><path d="M12 6v6l4 2" /></svg>
              <span>{{ snoozeLabel }}</span>
            </div>
            <div v-if="secondaryMeta" class="chat-result-secondary muted">{{ secondaryMeta }}</div>
            <div v-if="previewText" class="chat-first-preview">
              <div class="chat-first-preview-bubble" :class="previewToneClass">
                <span v-if="previewIsDraft">{{ t('Draft:') }} </span>
                {{ previewText }}
              </div>
            </div>
          </div>
        </a>
      </RouterLink>
    </div>

    <div class="chat-result-badges">
      <slot name="badges"></slot>
      <button
        v-if="actions"
        type="button"
        class="chat-list-row__actions-button"
        data-chat-actions-trigger
        aria-label="Chat actions"
        title="Chat actions"
        aria-haspopup="menu"
        :aria-expanded="actionsOpen"
        @click.stop="openActionsFromButton"
      >
        <SvgIcon name="more-horizontal" size="16" />
      </button>
    </div>
  </article>
</template>

<script setup lang="ts">
import { computed, ref } from 'vue';
import type { ChatReadState } from '@/types/api';
import { translate as t } from '@/i18n';
import { RouterLink, type RouteLocationRaw } from 'vue-router';
import type { ChatListActionsAnchor } from '@/components/ChatListActionsMenu.vue';
import ChatGenerationStateIndicator from '@/components/chat/ChatGenerationStateIndicator.vue';
import SvgIcon from '@/components/icons/SvgIcon.vue';

type GenerationState = 'generating' | 'reconnecting' | 'done' | 'error' | 'canceled';

export type ChatListRowActionsRequest = {
  anchor: ChatListActionsAnchor;
  source: 'button' | 'contextmenu';
};

interface Props {
  to: RouteLocationRaw;
  stack?: boolean;
  title: string;
  configLabel?: string | null;
  metaText: string;
  secondaryMeta?: string | null;
  previewText?: string | null;
  previewRole?: 'user' | 'assistant' | null;
  previewIsDraft?: boolean;
  generationState?: GenerationState | null;
  readState?: ChatReadState;
  actions?: boolean;
  actionsOpen?: boolean;
}

const props = withDefaults(defineProps<Props>(), {
  stack: false,
  configLabel: null,
  secondaryMeta: null,
  previewText: null,
  previewRole: null,
  previewIsDraft: false,
  generationState: null,
  actions: false,
  actionsOpen: false,
});

const emit = defineEmits<{
  navigate: [to: RouteLocationRaw, event: MouseEvent];
  'open-actions': [request: ChatListRowActionsRequest];
}>();

const primaryLinkRef = ref<HTMLAnchorElement | null>(null);

function openActionsFromButton(event: MouseEvent) {
  const button = event.currentTarget as HTMLElement;
  const rect = button.getBoundingClientRect();
  emit('open-actions', {
    anchor: { x: rect.right, y: rect.bottom + 4, flipY: rect.top - 4, align: 'end' },
    source: 'button',
  });
}

function handleContextMenu(event: MouseEvent) {
  if (!props.actions) return;

  const target = event.target as Element | null;
  const link = target?.closest('a');
  // The primary link wraps the preview too. Only its name and the focused link use the browser menu.
  if (link && (link !== primaryLinkRef.value || target === link || target?.closest('.chat-result-name'))) return;

  event.preventDefault();

  // Keyboard-invoked context menus report zero coordinates; anchor to the row instead.
  if (event.clientX === 0 && event.clientY === 0) {
    const rect = (event.currentTarget as HTMLElement).getBoundingClientRect();
    emit('open-actions', {
      anchor: { x: rect.left + 12, y: rect.top + 12, align: 'start' },
      source: 'contextmenu',
    });
    return;
  }

  emit('open-actions', {
    anchor: { x: event.clientX, y: event.clientY, align: 'start' },
    source: 'contextmenu',
  });
}

const isPlainLeftClick = (event: MouseEvent) =>
  event.button === 0 && !event.metaKey && !event.altKey && !event.ctrlKey && !event.shiftKey;

function handleClick(event: MouseEvent, navigate: (event?: MouseEvent) => void) {
  if (event.defaultPrevented || !isPlainLeftClick(event)) return;
  if (!props.stack) {
    navigate(event);
    return;
  }
  event.preventDefault();
  emit('navigate', props.to, event);
}

const snoozeLabel = computed(() => t('Snoozed until {date}', { date: props.readState?.snoozed_until ? new Date(props.readState.snoozed_until).toLocaleString() : '' }));

const rowToneClass = computed(() => ({
  'chat-list-row--unread': Boolean(props.readState?.is_unread),
}));

const previewToneClass = computed(() => ({
  'chat-preview--user': !props.previewIsDraft && props.previewRole === 'user',
  'chat-preview--assistant': !props.previewIsDraft && props.previewRole === 'assistant',
  'chat-preview--draft': props.previewIsDraft,
}));
</script>

<style scoped>
.chat-list-row {
  align-items: flex-start;
}

.chat-list-row__content {
  flex: 1 1 auto;
  min-width: 0;
}

.chat-list-row__primary {
  display: block;
  min-width: 0;
  color: inherit;
  text-decoration: none;
}

.chat-list-row__primary:hover .chat-result-name {
  text-decoration: underline;
  text-underline-offset: 2px;
}

.chat-list-row__primary:focus-visible {
  outline: 2px solid var(--color-focus);
  outline-offset: 2px;
  border-radius: 6px;
}

.chat-result-title {
  display: flex;
  align-items: baseline;
  gap: 6px;
  flex-wrap: wrap;
}

.chat-result-meta {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
}

.chat-result-secondary {
  margin-top: 2px;
  font-size: 0.85rem;
}

.chat-result-name {
  font-weight: 400;
}

.chat-list-row--unread .chat-result-name { font-weight: 700; }
.chat-unread-dot { width: 7px; height: 7px; border-radius: 50%; background: currentColor; flex: 0 0 auto; align-self: center; }
.chat-snoozed { display: inline-flex; align-items: center; gap: 6px; margin-top: 6px; padding: 3px 7px; border-radius: 6px; background: var(--color-surface-muted); color: var(--color-text); font-size: 0.85rem; }
.chat-snoozed svg { flex: 0 0 auto; }

.chat-result-config {
  color: var(--color-text-muted);
  font-size: 0.85rem;
}

.chat-result-badges {
  display: inline-flex;
  align-items: center;
  gap: 6px;
  flex-wrap: wrap;
  justify-content: flex-end;
}

.chat-list-row__actions-button {
  width: 28px;
  height: 28px;
  padding: 0;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  border: 1px solid transparent;
  border-radius: 8px;
  background: transparent;
  color: var(--color-text-muted);
}

.chat-list-row__actions-button:hover,
.chat-list-row__actions-button[aria-expanded='true'] {
  background: var(--color-surface-hover);
  border-color: var(--color-border-strong);
  color: var(--color-text);
}

.chat-list-row__actions-button:focus-visible {
  outline: 2px solid var(--color-focus);
  outline-offset: 1px;
}

@media (hover: hover) and (pointer: fine) {
  .chat-list-row__actions-button {
    opacity: 0;
  }

  .chat-list-row:hover .chat-list-row__actions-button,
  .chat-list-row:focus-within .chat-list-row__actions-button,
  .chat-list-row__actions-button[aria-expanded='true'] {
    opacity: 1;
  }
}

.chat-first-preview {
  margin-top: 6px;
}

.chat-first-preview-bubble {
  display: inline-block;
  max-width: 100%;
  padding: 6px 10px;
  border-radius: 12px;
  background: var(--color-surface-muted);
  color: var(--color-text);
  font-size: 0.9rem;
  line-height: 1.35;
  text-decoration: none;
}

.chat-first-preview-bubble.chat-preview--user {
  background: var(--color-chat-user-bg);
}

.chat-first-preview-bubble.chat-preview--assistant {
  background: var(--color-chat-assistant-bg);
}

.chat-first-preview-bubble.chat-preview--draft {
  color: var(--color-text-muted);
}

.chat-list-row__primary:hover .chat-first-preview-bubble {
  text-decoration: none;
}
</style>
