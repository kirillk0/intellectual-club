<template>
  <ModalWindow
    :open="open"
    :modal-class="[
      'attachment-preview-modal',
      { 'attachment-preview-modal--fullscreen': fullscreen },
    ]"
    :backdrop-class="{ 'attachment-preview-backdrop--fullscreen': fullscreen }"
    :aria-label="title"
    :close-on-backdrop="!fullscreen"
    @cancel="handleCancel"
  >
    <div
      class="attachment-preview-header"
      :class="{ 'attachment-preview-header--fullscreen': fullscreen }"
    >
      <div v-if="!fullscreen" class="attachment-preview-title-wrap">
        <h3 class="attachment-preview-title">
          <a
            v-if="url && errorText && !file && (kind === 'docx' || kind === 'xlsx')"
            class="attachment-preview-title-link"
            :href="url"
            :download="title"
            :aria-label="translate('Download {name}', { name: title })"
          >
            <SvgIcon name="import" />
            <span class="attachment-preview-filename">{{ title }}</span>
          </a>
          <button
            v-else-if="url"
            type="button"
            class="attachment-preview-title-link"
            :disabled="downloadPending"
            :aria-label="translate('Download {name}', { name: title })"
            :title="translate('Download {name}', { name: title })"
            @click="emit('download')"
          >
            <SvgIcon name="import" />
            <span class="attachment-preview-filename">{{ title }}</span>
          </button>
          <span v-else>{{ title }}</span>
        </h3>
      </div>
      <div class="attachment-preview-actions">
        <button
          v-if="canNavigate && !fullscreen"
          type="button"
          class="attachment-preview-action"
          :aria-label="translate('Previous attachment')"
          :title="translate('Previous attachment')"
          @click="emit('prev')"
        >
          <SvgIcon name="chevron-left" />
        </button>
        <button
          v-if="canNavigate && !fullscreen"
          type="button"
          class="attachment-preview-action"
          :aria-label="translate('Next attachment')"
          :title="translate('Next attachment')"
          @click="emit('next')"
        >
          <SvgIcon name="chevron-right" />
        </button>
        <button
          v-if="!fullscreen"
          type="button"
          class="attachment-preview-action"
          :aria-label="translate('Open full-screen preview')"
          :title="translate('Open full-screen preview')"
          @click="fullscreen = true"
        >
          <SvgIcon name="maximize" />
        </button>
        <button
          v-if="fullscreen"
          type="button"
          class="attachment-preview-action attachment-preview-action--fullscreen-close"
          :aria-label="translate('Exit full-screen preview')"
          :title="translate('Exit full-screen preview')"
          @click="fullscreen = false"
        >
          <SvgIcon name="minimize" />
        </button>
        <button
          v-else
          type="button"
          class="attachment-preview-action attachment-preview-action--close"
          :aria-label="translate('Close preview')"
          :title="translate('Close preview')"
          @click="handleClose"
        >
          <SvgIcon name="x" />
        </button>
      </div>
    </div>

    <div
      class="attachment-preview-content"
      :class="{ 'attachment-preview-content--fullscreen': fullscreen }"
    >
      <div v-if="loading" class="muted attachment-preview-state">
        {{ translate('Loading attachment…') }}
      </div>
      <div v-else-if="errorText" class="error-text attachment-preview-state">{{ errorText }}</div>
      <div v-else-if="mediaError" class="attachment-preview-state muted">
        {{ translate('This browser cannot preview this file. Download it to open it in another application.') }}
      </div>
      <OfficeAttachmentPreview
        v-else-if="open && file && (kind === 'docx' || kind === 'xlsx')"
        :key="url"
        :kind="kind"
        :file="file"
        :title="title"
        class="attachment-preview-office"
      />
      <div v-else-if="kind === 'video' || kind === 'audio'" class="attachment-preview-media-wrap">
        <component
          :is="kind"
          :key="url"
          class="attachment-preview-media"
          :src="url"
          :aria-label="title"
          controls
          playsinline
          preload="metadata"
          @error="mediaError = true"
        />
      </div>
      <PdfAttachmentPreview
        v-else-if="open && url && kind === 'pdf'"
        :key="url"
        :url="url"
        :title="title"
        class="attachment-preview-pdf"
      />
      <div
        v-else-if="kind === 'image'"
        ref="imageWrapEl"
        class="attachment-preview-image-wrap"
        :class="{ 'attachment-preview-image-wrap--zoomed': imageZoom.isZoomed.value }"
      >
        <img
          ref="imageEl"
          class="attachment-preview-image"
          :class="{ 'attachment-preview-image--interactive': canNavigate && !imageZoom.isZoomed.value }"
          :style="imageZoom.contentStyle.value"
          :src="url"
          :alt="title"
          @click="handleImageClick"
        />
      </div>
      <div v-else-if="kind === 'markdown'" ref="markdownWrapEl" class="attachment-preview-markdown">
        <div ref="markdownContentEl" class="message assistant attachment-preview-message">
          <div class="bubble">
            <div ref="markdownEl" class="message-content chat-markdown" v-html="markdownHtml"></div>
          </div>
        </div>
      </div>
      <iframe
        v-else-if="kind === 'html'"
        :key="url || title"
        class="attachment-preview-html"
        :srcdoc="htmlValue"
        :title="title"
        sandbox="allow-scripts allow-modals"
        allow="camera 'none'; microphone 'none'; geolocation 'none'; clipboard-read 'none'; clipboard-write 'none'"
        referrerpolicy="no-referrer"
      ></iframe>
      <div v-else-if="kind === 'text'" ref="textWrapEl" class="attachment-preview-text-wrap">
        <pre ref="textContentEl" class="attachment-preview-text">{{ textValue || '—' }}</pre>
      </div>
      <div v-else class="attachment-preview-state muted">
        {{ translate('Preview is not available for this file type.') }}
      </div>
    </div>
  </ModalWindow>
</template>

<script setup lang="ts">
import { computed, nextTick, onMounted, onUpdated, ref, watch } from 'vue';

import ModalWindow from '@/components/ModalWindow.vue';
import OfficeAttachmentPreview from './OfficeAttachmentPreview.vue';
import PdfAttachmentPreview from './PdfAttachmentPreview.vue';
import SvgIcon from '@/components/icons/SvgIcon.vue';
import type { AttachmentPreviewKind } from '@/features/chat/attachments';
import { translate } from '@/i18n';
import { enhanceRenderedChatMessageHtml, renderChatMessageHtml } from '@/utils/chatMarkdown';
import { usePanPinchZoom, useScrollPinchZoom } from '@/utils/pinchZoom';

interface Props {
  open: boolean;
  title: string;
  url?: string;
  kind: AttachmentPreviewKind;
  canNavigate?: boolean;
  loading?: boolean;
  downloadPending?: boolean;
  error?: string;
  text?: string;
  file?: Blob | null;
}

const props = defineProps<Props>();
const emit = defineEmits<{
  (e: 'close'): void;
  (e: 'prev'): void;
  (e: 'next'): void;
  (e: 'download'): void;
}>();

const errorText = computed(() => (props.error || '').trim());
const textValue = computed(() => props.text ?? '');
const htmlValue = computed(() => addHtmlPreviewNavigationGuard(textValue.value));
const markdownHtml = computed(() => renderChatMessageHtml(textValue.value, { highlightCode: true }));
const markdownEl = ref<HTMLElement | null>(null);
const imageWrapEl = ref<HTMLElement | null>(null);
const imageEl = ref<HTMLElement | null>(null);
const markdownWrapEl = ref<HTMLElement | null>(null);
const markdownContentEl = ref<HTMLElement | null>(null);
const textWrapEl = ref<HTMLElement | null>(null);
const textContentEl = ref<HTMLElement | null>(null);

const imageZoom = usePanPinchZoom(imageWrapEl, imageEl);
const markdownZoom = useScrollPinchZoom(markdownWrapEl, markdownContentEl);
const textZoom = useScrollPinchZoom(textWrapEl, textContentEl);

const fullscreen = ref(false);
const mediaError = ref(false);

const resetPreviewZoom = () => {
  imageZoom.reset();
  markdownZoom.reset();
  textZoom.reset();
};

watch(
  () => [props.open, props.url, props.kind],
  () => {
    mediaError.value = false;
    resetPreviewZoom();
  }
);

watch(fullscreen, () => {
  markdownZoom.reset();
  textZoom.reset();
  void nextTick(() => {
    imageZoom.clampToBounds();
  });
});
let enhanceMarkdownToken = 0;

const htmlPreviewNavigationGuard = [
  '<script>',
  'document.addEventListener("click",function(event){',
  'var anchor=event.target instanceof Element?event.target.closest("a[href]"):null;',
  'if(!anchor)return;',
  'var href=anchor.getAttribute("href");',
  'if(!href||href.charAt(0)!=="#")return;',
  'var fragment=href.slice(1);',
  'var id;',
  'try{id=decodeURIComponent(fragment);}catch(_error){id=fragment;}',
  'var target=id?(document.getElementById(id)||document.getElementsByName(id)[0]):document.documentElement;',
  'if(!target)return;',
  'event.preventDefault();',
  'target.scrollIntoView({block:"start"});',
  '},true);',
  '</scr' + 'ipt>',
].join('');

function addHtmlPreviewNavigationGuard(html: string): string {
  const headMatch = /<head(?:\s[^>]*)?>/iu.exec(html);
  if (headMatch?.index !== undefined) {
    const insertAt = headMatch.index + headMatch[0].length;
    return `${html.slice(0, insertAt)}${htmlPreviewNavigationGuard}${html.slice(insertAt)}`;
  }

  const doctypeMatch = /^\s*<!doctype[^>]*>/iu.exec(html);
  if (doctypeMatch) {
    const insertAt = doctypeMatch[0].length;
    return `${html.slice(0, insertAt)}${htmlPreviewNavigationGuard}${html.slice(insertAt)}`;
  }

  return `${htmlPreviewNavigationGuard}${html}`;
}

const scheduleEnhanceMarkdownHtml = () => {
  const token = ++enhanceMarkdownToken;

  void nextTick(async () => {
    const root = markdownEl.value;
    if (!root || token !== enhanceMarkdownToken) return;
    await enhanceRenderedChatMessageHtml(root, { highlightCode: true });
  });
};

onMounted(scheduleEnhanceMarkdownHtml);
onUpdated(scheduleEnhanceMarkdownHtml);

const handleImageClick = () => {
  if (props.kind !== 'image' || !props.canNavigate || imageZoom.shouldIgnoreClick()) return;
  emit('next');
};

const handleClose = () => {
  fullscreen.value = false;
  emit('close');
};

const handleCancel = () => {
  if (fullscreen.value) {
    fullscreen.value = false;
    return;
  }

  handleClose();
};
</script>

<style scoped>
:global(.modal.attachment-preview-modal) {
  width: min(980px, 96vw);
  max-width: 100%;
  box-sizing: border-box;
  grid-template-columns: minmax(0, 1fr);
}

:global(.modal-backdrop.attachment-preview-backdrop--fullscreen) {
  align-items: stretch;
  justify-content: stretch;
  padding: 0;
  background: var(--color-bg);
}

:global(.modal.attachment-preview-modal--fullscreen) {
  position: relative;
  width: 100%;
  max-width: none;
  height: 100dvh;
  max-height: none;
  padding: 0;
  border-radius: 0;
  box-shadow: none;
  overflow: hidden;
}

.attachment-preview-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 12px;
  min-width: 0;
  -webkit-user-select: none;
  user-select: none;
  margin-bottom: 12px;
}

.attachment-preview-header--fullscreen {
  position: absolute;
  z-index: 2;
  top: calc(12px + var(--app-safe-area-top));
  right: calc(12px + var(--app-safe-area-right));
  margin: 0;
  pointer-events: none;
}

.attachment-preview-header--fullscreen .attachment-preview-actions {
  pointer-events: auto;
}

.attachment-preview-title-wrap {
  min-width: 0;
  flex: 1 1 auto;
}

.attachment-preview-title {
  margin: 0;
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.attachment-preview-title-link {
  color: inherit;
  display: inline-flex;
  align-items: center;
  gap: 0.35em;
  min-width: 0;
  max-width: 100%;
  overflow: hidden;
  padding: 0;
  border: 0;
  background: transparent;
  font: inherit;
  text-align: left;
  text-decoration: underline;
  text-underline-offset: 0.12em;
  cursor: pointer;
}

.attachment-preview-title-link :deep(svg) {
  flex: 0 0 auto;
}

.attachment-preview-filename {
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.attachment-preview-title-link:hover:not(:disabled) {
  text-decoration-thickness: 2px;
}

.attachment-preview-title-link:disabled {
  cursor: progress;
  opacity: 0.7;
}

.attachment-preview-actions {
  display: flex;
  align-items: center;
  gap: 4px;
  flex: 0 0 auto;
}

.attachment-preview-action {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 36px;
  height: 36px;
  padding: 0;
  border: none;
  border-radius: 999px;
  background: transparent;
  color: var(--color-text-muted);
  cursor: pointer;
  transition:
    background-color 0.12s ease,
    color 0.12s ease;
}

.attachment-preview-action:hover {
  background: var(--color-surface-muted);
  color: var(--color-text);
}

.attachment-preview-action--close {
  font-size: 1.2rem;
}

.attachment-preview-action--fullscreen-close {
  border: 1px solid var(--color-border-strong);
  background: var(--color-surface);
  color: var(--color-text);
  box-shadow: var(--shadow-modal);
}

.attachment-preview-content {
  min-width: 0;
  min-height: 0;
}

.attachment-preview-content--fullscreen {
  width: 100%;
  height: 100%;
  overflow: hidden;
}

.attachment-preview-content--fullscreen > .attachment-preview-state {
  display: flex;
  align-items: center;
  justify-content: center;
  height: 100%;
  margin: 0;
  padding: 24px;
}

.attachment-preview-state {
  margin-top: 8px;
}

.attachment-preview-image-wrap {
  display: flex;
  align-items: center;
  justify-content: center;
  border: 1px solid var(--color-border-strong);
  border-radius: 12px;
  background: var(--color-surface-muted);
  min-height: min(320px, 70vh);
  max-height: 70vh;
  overflow: hidden;
  isolation: isolate;
  touch-action: none;
}

.attachment-preview-image {
  display: block;
  max-width: 100%;
  max-height: 70vh;
  object-fit: contain;
  user-select: none;
  -webkit-user-select: none;
}

.attachment-preview-image--interactive {
  cursor: pointer;
}

.attachment-preview-content--fullscreen .attachment-preview-image-wrap {
  width: 100%;
  height: 100%;
  min-height: 0;
  max-height: none;
  border: 0;
  border-radius: 0;
}

.attachment-preview-content--fullscreen .attachment-preview-image {
  max-height: 100%;
}

.attachment-preview-text-wrap {
  box-sizing: border-box;
  max-height: 70vh;
  overflow: auto;
  border: 1px solid var(--color-border-strong);
  border-radius: 12px;
  padding: 14px 16px;
  background: var(--color-surface-muted);
  touch-action: pan-x pan-y;
}

.attachment-preview-text {
  margin: 0;
  white-space: pre-wrap;
  word-break: break-word;
}

.attachment-preview-content--fullscreen .attachment-preview-text-wrap {
  width: 100%;
  height: 100%;
  max-height: none;
  border: 0;
  border-radius: 0;
  padding:
    calc(20px + var(--app-safe-area-top))
    calc(20px + var(--app-safe-area-right))
    calc(20px + var(--app-safe-area-bottom))
    calc(20px + var(--app-safe-area-left));
}

.attachment-preview-media-wrap {
  display: flex;
  align-items: center;
  justify-content: center;
  min-height: 160px;
}

.attachment-preview-media {
  display: block;
  width: 100%;
  max-height: 70vh;
}

.attachment-preview-content--fullscreen .attachment-preview-media-wrap {
  height: 100%;
  padding: 16px;
  box-sizing: border-box;
}

.attachment-preview-content--fullscreen .attachment-preview-media {
  max-height: 100%;
}

.attachment-preview-office,
.attachment-preview-html,
.attachment-preview-pdf {
  display: block;
  width: 100%;
  height: min(70vh, 720px);
  min-height: min(320px, 70vh);
  box-sizing: border-box;
  border: 1px solid var(--color-border-strong);
  border-radius: 12px;
  background: #fff;
}

.attachment-preview-office {
  overflow: auto;
  background: var(--color-surface);
}

.attachment-preview-pdf {
  overflow: hidden;
  background: var(--color-surface-muted);
}

.attachment-preview-content--fullscreen .attachment-preview-office,
.attachment-preview-content--fullscreen .attachment-preview-html,
.attachment-preview-content--fullscreen .attachment-preview-pdf {
  height: 100%;
  min-height: 0;
  border: 0;
  border-radius: 0;
}

.attachment-preview-markdown {
  max-height: 70vh;
  overflow: auto;
  padding: 2px;
  touch-action: pan-x pan-y;
}

.attachment-preview-content--fullscreen .attachment-preview-markdown {
  box-sizing: border-box;
  height: 100%;
  max-height: none;
  padding:
    calc(20px + var(--app-safe-area-top))
    calc(20px + var(--app-safe-area-right))
    calc(20px + var(--app-safe-area-bottom))
    calc(20px + var(--app-safe-area-left));
}

.attachment-preview-message {
  margin-bottom: 0;
}

.attachment-preview-message .bubble {
  margin-top: 0;
}
</style>
