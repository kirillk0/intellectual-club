<template>
  <div class="message" :class="[msg.role, { 'handoff-system-event': Boolean(handoffEventKind) }]">
    <div
      class="bubble"
      :class="{ typing: msg.status === 'generating', 'handoff-system-event__bubble': Boolean(handoffEventKind) }"
      :ref="setBubbleEl"
    >
      <button
        v-if="handoffEventKind"
        class="handoff-system-event__toggle"
        type="button"
        :aria-expanded="handoffEventOpen"
        :aria-label="handoffEventToggleLabel"
        @click="toggleHandoffEvent"
      >
        <span class="handoff-system-event__icon"><SvgIcon name="branch" size="16" /></span>
        <span class="handoff-system-event__label">{{ handoffEventLabel }}</span>
        <ChatGenerationStateIndicator
          v-if="handoffEventGenerationState"
          :state="handoffEventGenerationState"
          class="handoff-system-event__generation-state"
        />
        <SvgIcon
          name="chevron-right"
          class="handoff-system-event__chevron"
          :class="{ 'handoff-system-event__chevron--open': handoffEventOpen }"
        />
      </button>

      <div v-if="!handoffEventKind || handoffEventOpen" class="message-expanded-body">
      <ChatMessageWorkingBlock
        v-if="msg.role === 'assistant'"
        :message-id="messageId"
        :message-status="msg.status || null"
        :summary="msg.working || null"
        :step-index="workingState?.steps || []"
        :selected-step="workingState?.selectedStep || null"
        :message-media="messageMediaContents"
        :loading="Boolean(workingState?.loading)"
        :error="workingState?.error || ''"
        :open="workingOpen"
        @toggle="emit('toggle-working')"
        @step-select="(stepId) => emit('working-step-select', stepId)"
        @step-info="(step) => emit('step-info', step)"
        @content-open="(payload) => emit('content-open', payload)"
        @attachment-open="(payload) => emit('attachment-open', { ...payload, contents: previewAttachmentContents })"
      />

      <div ref="messageContentEl" class="message-content" @click="handleMessageContentClick" @error.capture="handleChatImageError">
        <template v-for="(entry, entryIdx) in messageTimeline" :key="entry.key">
          <div
            v-if="entry.kind === 'content'"
            class="message-answer-part"
            :class="{ 'message-steering-part': entry.steering }"
          >
            <div v-if="entry.steering" class="message-steering-label">
              {{ translate('Steering') }}
            </div>
            <span v-if="entry.showTimestamp && timelineEntryMeta(entry)" class="message-answer-time">
              {{ timelineEntryMeta(entry) }}
            </span>
            <div data-i18n-ignore v-html="entry.html"></div>
            <ChatMediaList
              v-if="entry.media?.length"
              :message-id="messageId"
              :contents="entry.media"
              @preview="(payload) => emit('attachment-open', { ...payload, contents: previewAttachmentContents })"
            />
          </div>
          <div
            v-else-if="entry.kind === 'checkpoint'"
            class="handoff-context"
            :data-step-sequence="entry.stepSequence"
          >
            <details
              v-for="section in entry.sections"
              :key="section.key"
              class="handoff-context__section"
              :class="section.itemType === 'handoff_history' ? 'handoff-context__history' : 'handoff-context__message'"
              @toggle="onHandoffToggle(section.key, $event)"
            >
              <summary>{{ handoffContextLabel(section.itemType) }}</summary>
              <div v-if="openHandoffs.has(section.key)" class="handoff-context__body">
                <div v-for="part in section.entries.value" :key="part.key" class="handoff-context__entry">
                  <div v-if="part.meta" class="handoff-context__meta">{{ part.meta }}</div>
                  <div v-if="part.html" data-i18n-ignore v-html="part.html"></div>
                  <button
                    v-if="messageId && part.fullTextContentId"
                    class="link handoff-context__full-text"
                    type="button"
                    @click="emit('content-open', { messageId, contentId: part.fullTextContentId, title: handoffContextLabel(section.itemType) })"
                  >
                    {{ translate('Show full text') }}
                  </button>
                </div>
                <ChatMediaList
                  v-if="section.media.length"
                  :message-id="messageId"
                  :contents="section.media"
                  @preview="(payload) => emit('attachment-open', { ...payload, contents: previewAttachmentContents })"
                />
              </div>
            </details>
          </div>
          <template v-else-if="entry.kind === 'handoff'">
            <div v-if="handoffEventKind" class="message-answer-part handoff-system-event__content">
              <span v-if="entry.showTimestamp && timelineEntryMeta(entry)" class="message-answer-time">
                {{ timelineEntryMeta(entry) }}
              </span>
              <div v-if="entry.html.value" data-i18n-ignore v-html="entry.html.value"></div>
              <ChatMediaList
                v-if="entry.media.length"
                :message-id="messageId"
                :contents="entry.media"
                @preview="(payload) => emit('attachment-open', { ...payload, contents: previewAttachmentContents })"
              />
            </div>
            <details v-else class="handoff-inline-event" @toggle="onHandoffToggle(entry.key, $event)">
              <summary>{{ handoffItemLabel(entry.itemType) }}</summary>
              <div v-if="openHandoffs.has(entry.key)" class="handoff-inline-event__content">
                <div v-if="entry.html.value" data-i18n-ignore v-html="entry.html.value"></div>
                <ChatMediaList
                  v-if="entry.media.length"
                  :message-id="messageId"
                  :contents="entry.media"
                  @preview="(payload) => emit('attachment-open', { ...payload, contents: previewAttachmentContents })"
                />
              </div>
            </details>
          </template>
          <div v-else class="message-fork-entry">
            <RouterLink
              class="message-fork-card"
              :class="`message-fork-card--${entry.direction}`"
              :to="chatRoute(entry.relation.chat_id)"
              @click.capture="emit('relation-navigate', $event, entry.relation.chat_id)"
            >
              <span>{{ forkRelationLabel(entry) }}</span>
              <strong>{{ relationTitle(entry.relation) }}</strong>
              <ChatRelationToolLabel :name="entry.relation.parent_tool_name" />
              <ChatRelationIndicators
                v-if="entry.direction === 'child'"
                :relation="entry.relation"
                class="message-fork-card__indicators"
              />
            </RouterLink>
            <span v-if="timelineEntryMeta(entry)" class="message-fork-entry__meta">
              {{ timelineEntryMeta(entry) }}
            </span>
          </div>
          <hr
            v-if="msg.role === 'assistant' && entryIdx < messageTimeline.length - 1"
            class="message-answer-divider"
            aria-hidden="true"
          />
        </template>
      </div>

      <ChatMediaList
        v-if="regularMessageMediaContents.length"
        :message-id="messageId"
        :contents="regularMessageMediaContents"
        @preview="(payload) => emit('attachment-open', { ...payload, contents: previewAttachmentContents })"
      />

      <div
        v-if="msg.status === 'generating' && pollReconnecting"
        class="reconnect-indicator"
        role="status"
        aria-label="Reconnecting"
        title="Reconnecting"
      ></div>
      <div v-else-if="msg.status === 'generating'" class="typing-indicator" aria-label="Assistant is typing">
        <span></span><span></span><span></span>
      </div>

      <div v-else-if="msg.status === 'error'" class="status error">
        Error: {{ msg.error_detail || 'Provider error' }}
        <button v-if="canRetry" class="link retry-link" type="button" :disabled="retrying" @click="emit('retry')">
          Retry
        </button>
      </div>

      <div v-else-if="msg.status === 'canceled'" class="status muted">
        Canceled
        <button v-if="canRetry" class="link retry-link" type="button" :disabled="retrying" @click="emit('retry')">
          Retry
        </button>
      </div>

      <div
        v-if="generationConfigNoteText"
        class="generation-config-note"
        role="note"
        :title="generationConfigNoteTitle"
        data-i18n-ignore
      >
        <span class="generation-config-note__label">{{ generationConfigNoteText }}</span>
      </div>

      <div class="message-footer">
        <div class="message-meta">
          <span class="message-number">#{{ index + 1 }}</span>
          {{ metaLabel }}
          <span v-if="msg.token_count != null"> · {{ formatEstimatedTokens(msg.token_count) }}</span>
          <span v-if="totalCostLabel != null"> · ${{ totalCostLabel }}</span>
        </div>
        <div class="message-actions">
          <span v-if="copied" class="copy-hint">
            {{ translate(copiedAll ? 'Copied all' : 'Copied') }}
          </span>
          <div class="spacer"></div>
          <button
            v-if="!historyLocked && msg.prev_sibling_id"
            class="icon-button message-action"
            type="button"
            @click="emit('switch-branch', 'prev')"
            aria-label="Switch to previous branch"
            title="Previous branch"
          >
            <SvgIcon name="chevron-left" />
          </button>
          <button class="icon-button message-action" type="button" @click="emit('copy')" :aria-label="`Copy message ${index + 1}`" title="Copy">
            <SvgIcon name="copy" />
          </button>
          <button
            v-if="!historyLocked && !hasHandoffSystemEvent"
            class="icon-button message-action"
            type="button"
            :disabled="branchDisabled"
            @click="emit('branch')"
            :aria-label="`Branch from message ${index + 1}`"
            title="Branch"
          >
            <SvgIcon name="branch" />
          </button>
          <button
            v-if="!historyLocked && msg.next_sibling_id"
            class="icon-button message-action"
            type="button"
            @click="emit('switch-branch', 'next')"
            aria-label="Switch to next branch"
            title="Next branch"
          >
            <SvgIcon name="chevron-right" />
          </button>
          <button
            v-if="showMoreActions"
            ref="moreMenuButtonRef"
            class="icon-button message-action"
            type="button"
            aria-haspopup="menu"
            :aria-expanded="moreMenuOpen"
            :aria-label="`More actions for message ${index + 1}`"
            title="More actions"
            @click.stop="toggleMoreMenu"
          >
            <SvgIcon name="more-horizontal" />
          </button>
        </div>
      </div>
      </div>

      <Teleport to="body">
        <div
          v-if="moreMenuOpen"
          ref="moreMenuRef"
          class="dropdown floating-dropdown message-actions-menu"
          role="menu"
          :style="moreMenuStyle"
        >
          <button
            v-if="hasMessageStats"
            class="menu-item message-actions-menu__item"
            type="button"
            role="menuitem"
            :aria-label="`Show message stats for message ${index + 1}`"
            title="Stats"
            @click="emitMessageStats"
          >
            <span class="message-actions-menu__icon">
              <SvgIcon name="bar-chart" size="16" />
            </span>
            <span class="message-actions-menu__label">Stats</span>
          </button>
          <button
            v-if="!readonly"
            class="menu-item message-actions-menu__item"
            :class="{ 'message-actions-menu__item--active': Boolean(msg.bookmarked) }"
            type="button"
            role="menuitemcheckbox"
            :disabled="!messageId || bookmarking"
            :aria-label="bookmarkLabel"
            :aria-checked="bookmarkPressed"
            @click="emitBookmark"
          >
            <span
              class="message-actions-menu__icon"
              :class="{ 'message-actions-menu__icon--active': Boolean(msg.bookmarked) }"
            >
              <SvgIcon name="bookmark" size="16" />
            </span>
            <span class="message-actions-menu__label">Bookmark</span>
          </button>
          <button
            v-if="!historyLocked && !hasHandoffSystemEvent"
            class="menu-item message-actions-menu__item"
            type="button"
            role="menuitem"
            :disabled="!messageId || msg.status === 'generating'"
            :aria-label="`Edit message ${index + 1}`"
            @click="emitEdit"
          >
            <span class="message-actions-menu__icon">
              <SvgIcon name="edit" size="16" />
            </span>
            <span class="message-actions-menu__label">Edit</span>
          </button>
          <button
            v-if="!historyLocked && !hasHandoffSystemEvent"
            class="menu-item message-actions-menu__item"
            type="button"
            role="menuitem"
            :disabled="branchToNewChatDisabled"
            :aria-label="`Branch message ${index + 1} to new chat`"
            title="Branch to new chat"
            @click="emitBranchNewChat"
          >
            <span class="message-actions-menu__icon">
              <SvgIcon name="branch" size="16" />
            </span>
            <span class="message-actions-menu__label">Branch to new chat</span>
          </button>
          <button
            v-if="canMoveBranchToNewChat"
            class="menu-item message-actions-menu__item"
            type="button"
            role="menuitem"
            :disabled="moveBranchToNewChatDisabled"
            :aria-label="moveBranchToNewChatAriaLabel"
            :title="moveBranchToNewChatTitle"
            @click="emitMoveBranchNewChat"
          >
            <span class="message-actions-menu__icon">
              <SvgIcon name="branch" size="16" />
            </span>
            <span class="message-actions-menu__label">{{ moveBranchToNewChatLabel }}</span>
          </button>
          <button
            v-if="!historyLocked && !hasHandoffSystemEvent"
            class="menu-item message-actions-menu__item danger"
            type="button"
            role="menuitem"
            :disabled="!canDelete"
            :aria-label="`Delete message ${index + 1}`"
            :title="deleteTitle"
            @click="emitDelete"
          >
            <span class="message-actions-menu__icon">
              <SvgIcon name="delete" size="16" />
            </span>
            <span class="message-actions-menu__label">Delete</span>
          </button>
        </div>
      </Teleport>
    </div>
  </div>
</template>

<script setup lang="ts">
import { computed, nextTick, onBeforeUnmount, onMounted, onUpdated, ref, watch, type ComponentPublicInstance, type ComputedRef } from 'vue';
import DOMPurify from 'dompurify';
import { RouterLink } from 'vue-router';

import ChatGenerationStateIndicator from '@/components/chat/ChatGenerationStateIndicator.vue';
import ChatMediaList from '@/components/chat/ChatMediaList.vue';
import ChatRelationIndicators from '@/components/chat/ChatRelationIndicators.vue';
import ChatRelationToolLabel from '@/components/chat/ChatRelationToolLabel.vue';
import {
  chatMessageContainsHandoffSystemEvent,
  chatMessageDisplayItemIdentity,
  chatMessageDisplayItems,
  chatMessageHandoffSystemEventKind,
  handoffContextItemLabel,
  isHandoffContextItemType,
  isHandoffSystemEventItemType,
  isSteeringContentPart,
  sortedChatMessageContentParts,
  type HandoffSystemEventKind,
  type HandoffContextItemKind,
} from '@/features/chat/model/chatMessageContent';
import type { OpenWorkingState } from '@/features/chat/model/useChatMessageActions';
import type { ChatAttachmentOpenPayload } from '@/features/chat/attachments';
import type {
  ChatBranchMessage,
  ChatMessageContent,
  ChatMessageContentPart,
  ChatMessageStep,
  ChatRelationSummary,
  ChatUsageStats,
} from '@/types/api';
import {
  clickedChatAttachmentFileId,
  enhanceRenderedChatMessageHtml,
  handleChatImageError,
  largeImageFileIds,
  renderChatMessageHtml,
} from '@/utils/chatMarkdown';
import ChatMessageWorkingBlock from '@/components/chat/ChatMessageWorkingBlock.vue';
import { messageDisplayText } from '@/utils/chatItemText';
import { formatTimeOfDay } from '@/utils/dates';
import SvgIcon from '@/components/icons/SvgIcon.vue';
import { copyTextWithFallback } from '@/utils/clipboard';
import { translate } from '@/i18n';
import { formatEstimatedTokens } from '@/utils/tokens';

interface Props {
  message: ChatBranchMessage;
  index: number;
  metaLabel?: string;
  copied?: boolean;
  copiedAll?: boolean;
  retrying?: boolean;
  bookmarking?: boolean;
  branchingAssistantId?: number | null;
  branchingNewChatMessageId?: number | null;
  movingBranchToNewChatMessageId?: number | null;
  pollReconnecting?: boolean;
  workingOpen?: boolean;
  workingState?: OpenWorkingState | null;
  parentForkRelation?: ChatRelationSummary | null;
  forkRelations?: ChatRelationSummary[];
  canDelete?: boolean;
  deleteTitle?: string;
  readonly?: boolean;
  historyReadonly?: boolean;
  expectedHandoffEventKind?: HandoffSystemEventKind | null;
  // Label of this generation's pinned configuration when it differs from the chat selection.
  generationConfigMismatchLabel?: string;
  registerRef?: (el: HTMLElement | null) => void;
}

type TemplateRefValue = Element | ComponentPublicInstance | null;

const props = withDefaults(defineProps<Props>(), {
  metaLabel: '—',
  copied: false,
  copiedAll: false,
  retrying: false,
  bookmarking: false,
  branchingAssistantId: null,
  branchingNewChatMessageId: null,
  movingBranchToNewChatMessageId: null,
  pollReconnecting: false,
  workingOpen: false,
  workingState: null,
  parentForkRelation: null,
  forkRelations: () => [],
  canDelete: false,
  deleteTitle: 'Delete',
  readonly: false,
  expectedHandoffEventKind: null,
  generationConfigMismatchLabel: '',
});

const emit = defineEmits<{
  (e: 'toggle-working'): void;
  (e: 'copy'): void;
  (e: 'toggle-bookmark'): void;
  (e: 'edit'): void;
  (e: 'branch'): void;
  (e: 'branch-new-chat'): void;
  (e: 'move-branch-new-chat'): void;
  (e: 'message-stats'): void;
  (e: 'retry'): void;
  (e: 'delete'): void;
  (e: 'switch-branch', direction: 'prev' | 'next'): void;
  (e: 'working-step-select', stepId: number): void;
  (e: 'step-info', step: ChatMessageStep): void;
  (e: 'content-open', payload: { messageId: number; contentId: number; title: string }): void;
  (e: 'attachment-open', payload: ChatAttachmentOpenPayload): void;
  (e: 'relation-navigate', event: MouseEvent, chatId: number): void;
}>();

const msg = computed(() => props.message);
const messageId = computed(() => msg.value.id ?? null);
const handoffEventKind = computed(
  () => chatMessageHandoffSystemEventKind(msg.value) || props.expectedHandoffEventKind
);
const hasHandoffSystemEvent = computed(
  () => chatMessageContainsHandoffSystemEvent(msg.value) || Boolean(props.expectedHandoffEventKind)
);
const handoffEventOpen = ref(false);
const openHandoffs = ref(new Set<string>());
const onHandoffToggle = (key: string, event: Event) => {
  const details = event.currentTarget as HTMLDetailsElement;
  if (details.open) openHandoffs.value.add(key);
  else openHandoffs.value.delete(key);
};
const handoffEventLabel = computed(() => {
  if (handoffEventKind.value === 'handoff_request') return translate('Context compaction requested');
  if (msg.value.status === 'generating') return translate('Preparing context summary…');
  if (msg.value.status === 'error') return translate('Context compaction failed');
  if (msg.value.status === 'canceled') return translate('Context compaction canceled');
  return translate('Context summary prepared');
});
const handoffEventToggleLabel = computed(() =>
  translate(handoffEventOpen.value ? 'Hide compaction details' : 'Show compaction details')
);
const handoffEventGenerationState = computed<'generating' | 'error' | null>(() => {
  if (msg.value.status === 'generating') return 'generating';
  if (msg.value.status === 'error') return 'error';
  return null;
});
const handoffItemLabel = (itemType: HandoffSystemEventKind) =>
  translate(itemType === 'handoff_request' ? 'Compaction request' : 'Context summary');
const toggleHandoffEvent = () => {
  handoffEventOpen.value = !handoffEventOpen.value;
  if (!handoffEventOpen.value) moreMenuOpen.value = false;
};
const bookmarkPressed = computed(() => Boolean(msg.value.bookmarked));
const bookmarkLabel = computed(() =>
  msg.value.bookmarked ? `Remove bookmark for message ${props.index + 1}` : `Add bookmark for message ${props.index + 1}`
);
const hasMessageStatsValue = (value: unknown) => {
  if (value == null || value === '') return false;
  if (typeof value === 'number') return Number.isFinite(value);
  return true;
};

const hasUsageStats = (stats: ChatUsageStats | null | undefined) =>
  Boolean(stats) &&
  [
    stats!.input_tokens,
    stats!.cached_input_tokens,
    stats!.output_tokens,
    stats!.reasoning_tokens,
    stats!.time_to_first_token_ms,
    stats!.tokens_per_second,
    stats!.cost,
  ].some(hasMessageStatsValue);

// Subchat usage alone is enough: a delegating message may report none itself.
const hasMessageStats = computed(
  () => hasUsageStats(msg.value.usage?.total) || hasUsageStats(msg.value.usage?.subchat_total)
);

const historyLocked = computed(() => props.readonly || props.historyReadonly === true);
const showMoreActions = computed(() => !props.readonly || hasMessageStats.value);
const moreMenuOpen = ref(false);
const moreMenuRef = ref<HTMLElement | null>(null);
const moreMenuButtonRef = ref<HTMLElement | null>(null);
const moreMenuStyle = ref<Record<string, string>>({});
const messageContentEl = ref<HTMLElement | null>(null);
let enhanceMessageContentToken = 0;

const generationConfigNoteText = computed(() => {
  if (msg.value.status !== 'generating' || !props.generationConfigMismatchLabel) return '';
  return translate('Generating with {label}', { label: props.generationConfigMismatchLabel });
});

const generationConfigNoteTitle = computed(() =>
  generationConfigNoteText.value
    ? translate(
        'Current response is being generated with {label}. The selected configuration applies to the next message.',
        { label: props.generationConfigMismatchLabel }
      )
    : undefined
);

const canRetry = computed(
  () =>
    !historyLocked.value &&
    !hasHandoffSystemEvent.value &&
    Boolean(messageId.value) &&
    (msg.value.working?.step_count || 0) > 0
);

const shouldHighlightCode = computed(() => msg.value.status !== 'generating');

const sortBySequence = <T extends { sequence?: number | null }>(a: T, b: T) => {
  const aSeq = typeof a.sequence === 'number' && Number.isFinite(a.sequence) ? a.sequence : 0;
  const bSeq = typeof b.sequence === 'number' && Number.isFinite(b.sequence) ? b.sequence : 0;
  return aSeq - bSeq;
};

type MessagePart = {
  kind: 'content';
  key: string;
  html: string;
  timestamp: string;
  showTimestamp: boolean;
  steering: boolean;
  media?: ChatMessageContent[];
  stepSequence: number;
  itemSequence: number;
  sequence: number;
  stableId: number;
};

type HandoffPart = {
  kind: 'handoff';
  key: string;
  html: ComputedRef<string>;
  media: ChatMessageContent[];
  timestamp: string;
  showTimestamp: boolean;
  itemType: HandoffSystemEventKind;
  stepSequence: number;
  itemSequence: number;
  sequence: number;
  stableId: number;
};

type ForkPart = {
  kind: 'fork';
  key: string;
  relation: ChatRelationSummary;
  direction: 'parent' | 'child';
  timestamp: string;
  stepSequence: number;
  itemSequence: number;
  sequence: number;
  stableId: number;
};

type HandoffContextSection = {
  key: string;
  itemType: HandoffContextItemKind;
  entries: ComputedRef<StructuredHandoffEntry[]>;
  media: ChatMessageContent[];
};

type HandoffCheckpointPart = Omit<MessagePart, 'kind' | 'html' | 'steering'> & {
  kind: 'checkpoint';
  sections: HandoffContextSection[];
};

type MessageTimelineEntry = MessagePart | HandoffPart | HandoffCheckpointPart | ForkPart;

const timelineEntryMeta = (entry: Pick<MessageTimelineEntry, 'timestamp' | 'stepSequence'>) =>
  [
    entry.timestamp,
    Number.isInteger(entry.stepSequence) && entry.stepSequence > 0
      ? String(entry.stepSequence)
      : '',
  ]
    .filter(Boolean)
    .join(' · ');

const displayItemIdentity = chatMessageDisplayItemIdentity;

const messageMediaContents = computed(() =>
  (msg.value.content?.media || []).slice().sort(sortBySequence).filter((content) => content.kind === 'media')
);
const largeImageIds = computed(() => largeImageFileIds(messageMediaContents.value));
const renderMessage = (text: string) => renderChatMessageHtml(text, {
  highlightCode: shouldHighlightCode.value,
  codeCopyButtons: true,
  attachmentLinks: true,
  largeImageIds: largeImageIds.value,
});

type StructuredHandoffEntry = {
  key: string;
  html: string;
  meta: string;
  fullTextContentId: number | null;
};

const displayPartText = (part: ChatMessageContentPart) => messageDisplayText(
  part.handoff_entry?.role ?? msg.value.role,
  part.text,
  msg.value.status === 'generating' || part.content_text_truncated
);

// Legacy checkpoints can contain only a stripped HTML tag. Check that rare
// case without parsing Markdown or formatting metadata for the whole history.
const hasHandoffContent = (part: ChatMessageContentPart) => {
  if (part.content_text_truncated && part.content_id > 0) return true;
  const text = displayPartText(part).trim();
  if (/^<[a-z][\w-]*(?:\s[^<>]*)?>$/iu.test(text)) return Boolean(DOMPurify.sanitize(text));
  return Boolean(text);
};

const structuredHandoffEntry = (
  part: ChatMessageContentPart,
  index: number
): StructuredHandoffEntry => {
  const text = displayPartText(part);
  const metadata = part.handoff_entry;
  const entryKind = metadata?.entry_kind || 'message';
  const role = metadata?.role ? translate(metadata.role === 'assistant' ? 'Assistant' : 'User') : '';
  const timestamp = formatTimeOfDay(metadata?.created_at || part.created_at);

  return {
    key: `handoff-context-${part.content_id || index}`,
    html: text ? renderMessage(text) : '',
    meta: entryKind === 'message' ? [role, timestamp].filter(Boolean).join(' · ') : '',
    fullTextContentId: part.content_text_truncated && part.content_id > 0 ? part.content_id : null,
  };
};

const handoffContextLabel = handoffContextItemLabel;

const messageParts = computed<Array<MessagePart | HandoffPart | HandoffCheckpointPart>>(() => {
  const parts: Array<MessagePart | HandoffPart | HandoffCheckpointPart> = [];
  const sortedParts = sortedChatMessageContentParts(msg.value);

  for (const [index, part] of sortedParts.entries()) {
    if (isHandoffSystemEventItemType(part.item_type) || isHandoffContextItemType(part.item_type)) continue;
    if (msg.value.role === 'assistant' && isSteeringContentPart(part)) continue;
    const text = displayPartText(part);
    if (!text.trim()) continue;

    parts.push({
      kind: 'content',
      key:
        typeof part.content_id === 'number' && part.content_id > 0
          ? `content-${part.content_id}`
          : `content-${part.step_sequence || 0}-${part.item_sequence || 0}-${part.sequence || index}`,
      html: renderMessage(text),
      timestamp: formatTimeOfDay(part.created_at),
      showTimestamp: msg.value.role === 'assistant',
      steering: false,
      stepSequence: part.step_sequence || 0,
      itemSequence: part.item_sequence || 0,
      sequence: part.sequence || 0,
      stableId: part.content_id || index,
    });
  }

  const mediaContents = messageMediaContents.value;

  const displayItems = [...chatMessageDisplayItems(msg.value)].sort((left, right) =>
    (left.step_sequence || 0) - (right.step_sequence || 0) ||
    (left.item_sequence || 0) - (right.item_sequence || 0)
  );
  let checkpoint: HandoffCheckpointPart | null = null;

  for (const [index, item] of displayItems.entries()) {
    if (!isHandoffContextItemType(item.item_type)) checkpoint = null;
    const steering = msg.value.role === 'assistant' && item.item_type === 'steering';
    if (!steering && !isHandoffSystemEventItemType(item.item_type) && !isHandoffContextItemType(item.item_type)) continue;

    const identity = displayItemIdentity(item);
    const itemParts = sortedParts.filter((part) => displayItemIdentity(part) === identity);
    const itemMedia = mediaContents.filter((content) => displayItemIdentity(content) === identity);
    const firstPart = itemParts[0];

    if (steering) {
      const text = itemParts.map((part) => String(part.text ?? '')).join('\n\n');
      parts.push({
        kind: 'content', key: `steering-${identity}`, steering: true, media: itemMedia,
        html: text ? renderMessage(text) : '',
        timestamp: formatTimeOfDay(firstPart?.created_at), showTimestamp: true,
        stepSequence: item.step_sequence || 0, itemSequence: item.item_sequence || 0,
        sequence: 0, stableId: item.item_id || index,
      });
      continue;
    }

    if (isHandoffContextItemType(item.item_type)) {
      // Empty legacy sections must not pair with a later item.
      if (!itemMedia.length && !itemParts.some(hasHandoffContent)) {
        checkpoint = null;
        continue;
      }

      const section: HandoffContextSection = {
        key: `handoff-section-${identity}`,
        itemType: item.item_type,
        entries: computed(() => itemParts
          .filter((part) => part.text?.trim() || part.content_text_truncated)
          .map(structuredHandoffEntry)
          .filter((entry) => entry.html || entry.fullTextContentId)),
        media: itemMedia,
      };

      // Pair only adjacent history/summary items within the same step.
      if (
        checkpoint &&
        checkpoint.stepSequence === (item.step_sequence || 0) &&
        checkpoint.sections.at(-1)?.itemType === 'handoff_history' &&
        item.item_type === 'handoff_message'
      ) {
        checkpoint.sections.push(section);
      } else {
        checkpoint = {
          kind: 'checkpoint',
          key: `checkpoint-${identity}`,
          sections: [section],
          timestamp: formatTimeOfDay(firstPart?.created_at),
          showTimestamp: false,
          stepSequence: item.step_sequence || 0,
          itemSequence: item.item_sequence || 0,
          sequence: 0,
          stableId: item.item_id || index,
        };
        parts.push(checkpoint);
      }
      continue;
    }

    if (!isHandoffSystemEventItemType(item.item_type)) continue;
    parts.push({
      kind: 'handoff',
      key: `handoff-${identity || index}`,
      html: computed(() => {
        const text = itemParts.map(displayPartText).join('\n\n');
        return text ? renderMessage(text) : '';
      }),
      media: itemMedia,
      timestamp: formatTimeOfDay(firstPart?.created_at),
      showTimestamp: msg.value.role === 'assistant',
      itemType: item.item_type,
      stepSequence: item.step_sequence || 0,
      itemSequence: item.item_sequence || 0,
      sequence: 0,
      stableId: item.item_id || index,
    });
  }

  parts.sort((left, right) =>
    left.stepSequence - right.stepSequence ||
    left.itemSequence - right.itemSequence ||
    left.sequence - right.sequence ||
    left.stableId - right.stableId
  );

  if (msg.value.role === 'assistant' && msg.value.status !== 'generating' && parts.length > 0) {
    parts[parts.length - 1] = {
      ...parts[parts.length - 1],
      showTimestamp: false,
    };
  }

  return parts;
});

const messageTimeline = computed<MessageTimelineEntry[]>(() => {
  const childForks: ForkPart[] = props.forkRelations.map((relation) => ({
    kind: 'fork',
    key: `fork-child-${relation.chat_id}`,
    relation,
    direction: 'child',
    timestamp: formatTimeOfDay(relation.created_at),
    stepSequence: relation.anchor_step_sequence || 0,
    itemSequence: relation.anchor_item_sequence || 0,
    sequence: 0,
    stableId: relation.anchor_tool_call_item_id || relation.chat_id,
  }));

  const parentFork: ForkPart[] = props.parentForkRelation
    ? [
        {
          kind: 'fork',
          key: `fork-parent-${props.parentForkRelation.chat_id}`,
          relation: props.parentForkRelation,
          direction: 'parent',
          timestamp: formatTimeOfDay(props.parentForkRelation.created_at),
          stepSequence: props.parentForkRelation.anchor_step_sequence || 0,
          itemSequence: props.parentForkRelation.anchor_item_sequence || 0,
          sequence: 0,
          stableId:
            props.parentForkRelation.anchor_tool_call_item_id ||
            props.parentForkRelation.chat_id,
        },
      ]
    : [];

  return [...messageParts.value, ...parentFork, ...childForks].sort((left, right) =>
    left.stepSequence - right.stepSequence ||
    left.itemSequence - right.itemSequence ||
    left.sequence - right.sequence ||
    left.stableId - right.stableId
  );
});

const forkRelationLabel = (entry: ForkPart) => {
  if (entry.relation.kind === 'spawn') {
    return entry.direction === 'parent' ? translate('Spawned from') : translate('Spawned into');
  }

  return entry.direction === 'parent' ? translate('Fork of') : translate('Forked into');
};

const relationTitle = (relation: ChatRelationSummary) =>
  String(relation.note || `Chat #${relation.chat_id}`).trim() || `Chat #${relation.chat_id}`;

const chatRoute = (chatId: number) => ({
  path: `/chats/${chatId}`,
  state: { stack: true },
});

const regularMessageMediaContents = computed(() =>
  messageMediaContents.value.filter(
    (content) =>
      !(msg.value.role === 'assistant' && content.item_type === 'steering') &&
      !isHandoffSystemEventItemType(content.item_type) &&
      !isHandoffContextItemType(content.item_type)
  )
);

const previewAttachmentContents = computed(() => messageMediaContents.value);

const branchDisabled = computed(() => {
  if (!messageId.value) return true;
  if (historyLocked.value) return true;
  if (props.branchingAssistantId == null) return false;
  return props.branchingAssistantId === messageId.value;
});

const branchToNewChatDisabled = computed(() => {
  if (!messageId.value) return true;
  if (historyLocked.value) return true;
  if (props.branchingNewChatMessageId == null) return false;
  return true;
});

const hasSiblingBranches = computed(() => {
  if ((msg.value.siblings || []).length > 1) return true;
  return Boolean(msg.value.prev_sibling_id || msg.value.next_sibling_id);
});

const canMoveBranchToNewChat = computed(
  () => !historyLocked.value && !hasHandoffSystemEvent.value && hasSiblingBranches.value
);

const moveBranchToNewChatDisabled = computed(() => {
  if (!messageId.value) return true;
  if (historyLocked.value) return true;
  if (msg.value.status === 'generating') return true;
  if (props.movingBranchToNewChatMessageId == null) return false;
  return true;
});

const moveBranchToNewChatLabel = computed(() =>
  props.movingBranchToNewChatMessageId === messageId.value
    ? translate('Moving branch…')
    : translate('Move branch to new chat')
);

const moveBranchToNewChatTitle = computed(() => translate('Move branch to new chat'));
const moveBranchToNewChatAriaLabel = computed(() =>
  translate(`Move branch from message ${props.index + 1} to new chat`)
);

const updateMoreMenuPosition = () => {
  if (!moreMenuOpen.value) return;

  const button = moreMenuButtonRef.value;
  if (!button) return;

  const rect = button.getBoundingClientRect();
  const viewportPadding = 8;
  const gap = 6;
  const preferredWidth = 320;
  const availableWidth = Math.max(0, window.innerWidth - viewportPadding * 2);
  const minWidth = Math.min(260, availableWidth);
  const maxWidth = Math.max(minWidth, availableWidth);
  const width = Math.max(minWidth, Math.min(preferredWidth, maxWidth));
  const menuHeight = moreMenuRef.value?.scrollHeight ?? 0;
  const spaceBelow = Math.max(0, window.innerHeight - rect.bottom - gap - viewportPadding);
  const spaceAbove = Math.max(0, rect.top - gap - viewportPadding);
  const openAbove = menuHeight > spaceBelow && spaceAbove > spaceBelow;
  const availableHeight = Math.max(120, openAbove ? spaceAbove : spaceBelow);
  const clampedHeight = menuHeight > 0 ? Math.min(menuHeight, availableHeight) : availableHeight;
  const top = openAbove
    ? Math.max(viewportPadding, rect.top - gap - clampedHeight)
    : Math.min(rect.bottom + gap, window.innerHeight - viewportPadding - clampedHeight);
  const left = Math.min(
    Math.max(viewportPadding, rect.right - width),
    Math.max(viewportPadding, window.innerWidth - width - viewportPadding)
  );

  moreMenuStyle.value = {
    position: 'fixed',
    top: `${top}px`,
    left: `${left}px`,
    right: 'auto',
    width: `${width}px`,
    maxWidth: `${maxWidth}px`,
    maxHeight: `${availableHeight}px`,
    overflowY: 'auto',
    zIndex: '2000',
  };
};

const handleMoreMenuClickOutside = (event: MouseEvent) => {
  const target = event.target as Node | null;
  if (!target) return;
  if (moreMenuRef.value?.contains(target)) return;
  if (moreMenuButtonRef.value?.contains(target)) return;
  closeMoreMenu();
};

const handleMoreMenuKeydown = (event: KeyboardEvent) => {
  if (event.key !== 'Escape') return;
  closeMoreMenu();
};

const addMoreMenuListeners = () => {
  document.addEventListener('click', handleMoreMenuClickOutside, true);
  window.addEventListener('keydown', handleMoreMenuKeydown);
  window.addEventListener('resize', updateMoreMenuPosition);
  window.addEventListener('scroll', updateMoreMenuPosition, true);
};

const removeMoreMenuListeners = () => {
  document.removeEventListener('click', handleMoreMenuClickOutside, true);
  window.removeEventListener('keydown', handleMoreMenuKeydown);
  window.removeEventListener('resize', updateMoreMenuPosition);
  window.removeEventListener('scroll', updateMoreMenuPosition, true);
};

const closeMoreMenu = () => {
  if (!moreMenuOpen.value) return;
  moreMenuOpen.value = false;
  moreMenuStyle.value = {};
  removeMoreMenuListeners();
};

const openMoreMenu = async () => {
  if (!showMoreActions.value) return;
  moreMenuOpen.value = true;
  addMoreMenuListeners();
  await nextTick();
  updateMoreMenuPosition();
};

const toggleMoreMenu = async () => {
  if (moreMenuOpen.value) {
    closeMoreMenu();
    return;
  }

  await openMoreMenu();
};

const emitBookmark = () => {
  if (!messageId.value || props.bookmarking) return;
  closeMoreMenu();
  emit('toggle-bookmark');
};

const emitEdit = () => {
  if (!messageId.value || msg.value.status === 'generating' || hasHandoffSystemEvent.value) return;
  closeMoreMenu();
  emit('edit');
};

const emitBranchNewChat = () => {
  if (branchToNewChatDisabled.value || hasHandoffSystemEvent.value) return;
  closeMoreMenu();
  emit('branch-new-chat');
};

const emitMoveBranchNewChat = () => {
  if (moveBranchToNewChatDisabled.value || hasHandoffSystemEvent.value) return;
  closeMoreMenu();
  emit('move-branch-new-chat');
};

const emitMessageStats = () => {
  if (!hasMessageStats.value) return;
  closeMoreMenu();
  emit('message-stats');
};

const emitDelete = () => {
  if (!props.canDelete || hasHandoffSystemEvent.value) return;
  closeMoreMenu();
  emit('delete');
};

watch(showMoreActions, (visible) => {
  if (!visible) closeMoreMenu();
});

watch(messageId, () => {
  closeMoreMenu();
  handoffEventOpen.value = false;
  openHandoffs.value.clear();
});

const scheduleEnhanceMessageContent = () => {
  const token = ++enhanceMessageContentToken;

  void nextTick(async () => {
    const root = messageContentEl.value;
    if (!root || token !== enhanceMessageContentToken) return;
    await enhanceRenderedChatMessageHtml(root, { highlightCode: shouldHighlightCode.value });
  });
};

onMounted(scheduleEnhanceMessageContent);
onUpdated(scheduleEnhanceMessageContent);

onBeforeUnmount(() => {
  enhanceMessageContentToken += 1;
  removeMoreMenuListeners();
});

const totalCostLabel = computed(() => {
  const rawTotal = msg.value.usage?.combined_total_cost ?? msg.value.usage?.total_cost;
  if (rawTotal == null) return null;
  const total = typeof rawTotal === 'number' ? rawTotal : Number(rawTotal);
  if (!Number.isFinite(total)) return null;

  const roundedToCents = Math.round(total * 100) / 100;
  if (roundedToCents !== 0) return roundedToCents.toFixed(2);

  const absTotal = Math.abs(total);
  if (absTotal === 0) return '0.00';

  const decimalsForFirstSignificant = Math.ceil(-Math.log10(absTotal));
  const precision = Math.max(0, decimalsForFirstSignificant);
  const roundedToFirstSignificant =
    Math.round(total * 10 ** precision) / 10 ** precision;

  return roundedToFirstSignificant
    .toFixed(precision)
    .replace(/(\.\d*?[1-9])0+$/u, '$1')
    .replace(/\.0+$/u, '');
});

const setBubbleEl = (el: TemplateRefValue) => {
  props.registerRef?.(el instanceof HTMLElement ? el : null);
};

const setCopyButtonState = (button: HTMLButtonElement, copied: boolean) => {
  button.setAttribute('aria-label', copied ? 'Code copied' : 'Copy code');
  button.setAttribute('title', copied ? 'Code copied' : 'Copy code');
  button.classList.toggle('copied', copied);
};

const handleMessageContentClick = async (event: MouseEvent) => {
  const fileId = clickedChatAttachmentFileId(event);
  if (fileId) {
    event.preventDefault();
    event.stopPropagation();
    emit('attachment-open', { messageId: Number(messageId.value || 0), fileId, contents: previewAttachmentContents.value });
    return;
  }

  const target = event.target;
  if (!(target instanceof Element)) return;

  const button = target.closest<HTMLButtonElement>('button[data-code-copy-button="true"]');
  if (!button) return;

  const code = button.closest('.code-copy-block')?.querySelector('pre > code');
  const text = code?.textContent ?? '';
  if (!text) return;

  event.preventDefault();
  event.stopPropagation();

  const copied = await copyTextWithFallback(text, { promptLabel: 'Copy the code manually:' });
  if (!copied) return;

  setCopyButtonState(button, true);
  window.setTimeout(() => setCopyButtonState(button, false), 1200);
};
</script>

<style scoped>
.message-expanded-body {
  display: flex;
  flex-direction: column;
  gap: 8px;
  width: 100%;
  min-width: 0;
}

.generation-config-note {
  align-self: flex-start;
  display: inline-flex;
  align-items: center;
  max-width: 100%;
  min-width: 0;
  padding: 2px 8px;
  border: 1px solid var(--color-warning-border);
  border-radius: 999px;
  background: var(--color-warning-bg);
  color: var(--color-warning-text);
  font-size: 0.8rem;
  line-height: 1.35;
  cursor: help;
}

.generation-config-note__label {
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.message.handoff-system-event {
  align-items: stretch;
}

.message .bubble.handoff-system-event__bubble {
  padding: 0;
  overflow: hidden;
  border-color: var(--color-info-border);
  background: var(--color-info-bg);
  box-shadow: none;
}

.handoff-system-event__toggle {
  display: flex;
  align-items: center;
  gap: 9px;
  width: 100%;
  min-height: 40px;
  padding: 9px 11px;
  border: 0;
  background: transparent;
  color: var(--color-text);
  text-align: left;
  cursor: pointer;
}

.handoff-system-event__toggle:hover {
  background: var(--color-info-bg-strong);
}

.handoff-system-event__toggle:focus-visible {
  outline: 2px solid var(--color-primary);
  outline-offset: -2px;
}

.handoff-system-event__icon {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 25px;
  height: 25px;
  flex: 0 0 auto;
  border-radius: 7px;
  background: var(--color-info-bg-strong);
  color: var(--color-link);
}

.handoff-system-event__label {
  min-width: 0;
  flex: 1;
  font-size: 0.9rem;
  font-weight: 600;
}

.handoff-system-event__generation-state {
  flex: 0 0 auto;
}

.handoff-system-event__chevron {
  flex: 0 0 auto;
  color: var(--color-text-muted);
  transition: transform 140ms ease;
}

.handoff-system-event__chevron--open {
  transform: rotate(90deg);
}

.handoff-system-event__bubble > .message-expanded-body {
  padding: 2px 11px 10px;
  border-top: 1px solid var(--color-info-border);
}

.handoff-system-event__content {
  padding-top: 8px;
}

.handoff-inline-event {
  border: 1px solid var(--color-info-border);
  border-radius: 8px;
  background: var(--color-info-bg);
  overflow: hidden;
}

.handoff-inline-event > summary {
  padding: 8px 10px;
  color: var(--color-text-muted);
  font-size: 0.84rem;
  font-weight: 600;
  cursor: pointer;
}

.handoff-inline-event[open] > summary {
  border-bottom: 1px solid var(--color-info-border);
}

.handoff-inline-event__content {
  padding: 9px 10px;
}

.handoff-context {
  display: flex;
  flex-direction: column;
  gap: 8px;
}

.handoff-context__section {
  overflow: hidden;
  border: 1px solid var(--color-border);
  border-radius: 8px;
  background: var(--color-surface-muted);
}

.handoff-context__section > summary {
  padding: 8px 10px;
  color: var(--color-text-muted);
  font-size: 0.84rem;
  font-weight: 600;
  cursor: pointer;
}

.handoff-context__section[open] > summary {
  border-bottom: 1px solid var(--color-border);
}

.handoff-context__body {
  display: flex;
  flex-direction: column;
  gap: 10px;
  padding: 10px;
}

.handoff-context__entry + .handoff-context__entry {
  padding-top: 10px;
  border-top: 1px solid var(--color-border);
}

.handoff-context__meta {
  margin-bottom: 5px;
  color: var(--color-text-muted);
  font-size: 0.78rem;
}

.message-answer-part::after {
  content: '';
  display: block;
  clear: both;
}

.message-fork-entry {
  display: flex;
  align-items: center;
  gap: 8px;
  min-width: 0;
}

.message-fork-card {
  display: flex;
  flex: 1 1 auto;
  align-items: center;
  gap: 8px;
  min-width: 0;
  padding: 8px 10px;
  border: 1px solid var(--color-info-border);
  border-radius: 8px;
  background: var(--color-info-bg);
  color: var(--color-text);
  font-size: 0.9rem;
  text-decoration: none;
}

.message-fork-card:hover {
  border-color: var(--color-info-border-strong);
  background: var(--color-info-bg-strong);
}

.message-fork-card > span:not(.message-fork-card__indicators) {
  flex: 0 0 auto;
  color: var(--color-text-muted);
}

.message-fork-card strong {
  flex: 0 1 auto;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
  font-weight: 600;
}

.message-fork-card__indicators {
  margin-left: auto;
}

@media (max-width: 600px) {
  .message-fork-card {
    flex-wrap: wrap;
    row-gap: 3px;
  }

  .message-fork-card strong {
    flex: 1 1 0;
  }
}

.message-fork-entry__meta {
  flex: 0 0 auto;
  color: var(--color-text-muted);
  font-size: 0.78rem;
  line-height: 1.5;
  text-align: right;
  font-variant-numeric: tabular-nums;
  white-space: nowrap;
}

.message-steering-part {
  align-self: flex-end;
  width: min(88%, 760px);
  margin-left: auto;
  padding: 9px 11px;
  border: 1px solid var(--color-chat-user-border);
  border-radius: 10px;
  background: var(--color-chat-user-bg);
}

.message-steering-label {
  margin-bottom: 4px;
  color: var(--color-text-muted);
  font-size: 0.76rem;
  font-weight: 650;
  letter-spacing: 0.04em;
  text-transform: uppercase;
}

.message-answer-divider {
  border: 0;
  border-top: 1px solid var(--color-border-strong);
  margin: 10px 0;
}

.message-answer-time {
  float: right;
  margin-left: 12px;
  margin-bottom: 4px;
  font-size: 0.78rem;
  line-height: 1.5;
  color: var(--color-text-muted);
  font-variant-numeric: tabular-nums;
  white-space: nowrap;
}

.message-actions-menu {
  min-width: min(260px, calc(100vw - 16px));
}

.message-actions-menu__item {
  display: flex;
  align-items: center;
  gap: 10px;
  line-height: 1.2;
  color: var(--color-text);
}

.message-actions-menu__icon {
  width: 22px;
  height: 22px;
  border-radius: 6px;
  display: inline-flex;
  align-items: center;
  justify-content: center;
  flex: 0 0 auto;
  color: var(--color-text-muted);
}

.message-actions-menu__icon :deep(.svg-icon) {
  flex: 0 0 auto;
  stroke-width: 1.4;
}

.message-actions-menu__icon--active {
  background: var(--color-primary);
  color: var(--color-primary-contrast);
}

.message-actions-menu__icon--active :deep(.svg-icon) {
  stroke-width: 1.8;
}

.message-actions-menu__item.danger {
  color: var(--color-danger);
}

.message-actions-menu__item.danger .message-actions-menu__icon {
  color: var(--color-danger);
}

.message-actions-menu__item:disabled {
  cursor: not-allowed;
  opacity: 0.55;
}

.message-actions-menu__label {
  flex: 1;
  min-width: 0;
  overflow: hidden;
  overflow-wrap: normal;
  text-overflow: ellipsis;
  white-space: nowrap;
}
</style>
