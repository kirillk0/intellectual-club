<template>
  <div class="pdf-attachment-preview" :aria-busy="state === 'loading'">
    <div v-if="state === 'loading'" class="muted pdf-attachment-preview__state" role="status">
      {{ translate('Loading attachment…') }}
    </div>
    <div v-if="state === 'error'" class="muted pdf-attachment-preview__state" role="status">
      {{ translate('This browser cannot preview this file. Download it to open it in another application.') }}
    </div>
    <PdfPreview
      v-else
      class="pdf-attachment-preview__viewer"
      :class="{ 'pdf-attachment-preview__viewer--loading': state === 'loading' }"
      :url="url"
      :title="title"
      @ready="state = 'ready'"
      @error="state = 'error'"
    />
  </div>
</template>

<script setup lang="ts">
import { defineAsyncComponent, onErrorCaptured, ref } from 'vue';

import { translate } from '@/i18n';

const PdfPreview = defineAsyncComponent(() => import('./PdfPreview.vue'));

defineProps<{ url: string; title: string }>();
const state = ref<'loading' | 'ready' | 'error'>('loading');

// A missing lazy chunk should leave the attachment available for download.
onErrorCaptured(() => {
  state.value = 'error';
  return false;
});
</script>

<style scoped>
.pdf-attachment-preview {
  position: relative;
  display: flex;
  flex-direction: column;
  width: 100%;
  height: 100%;
  min-width: 0;
  min-height: 0;
}

.pdf-attachment-preview__state {
  position: absolute;
  inset: 0;
  z-index: 1;
  display: flex;
  align-items: center;
  justify-content: center;
  padding: 24px;
  text-align: center;
}

.pdf-attachment-preview__viewer {
  flex: 1 1 auto;
  min-width: 0;
  min-height: 0;
}

.pdf-attachment-preview__viewer--loading {
  visibility: hidden;
}
</style>
