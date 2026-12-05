<template>
  <component
    :is="as"
    class="row kb-list-item"
    :class="{
      'kb-list-item--with-controls': hasControls,
      disabled,
    }"
  >
    <div v-if="hasControls" class="kb-list-item__controls">
      <slot name="leading"></slot>
      <div v-if="slots.actions" class="kb-list-item__actions" @click.stop>
        <slot name="actions"></slot>
      </div>
    </div>

    <div class="kb-list-item__content-row">
      <component
        :is="bodyHref ? 'a' : 'div'"
        class="kb-list-item__body"
        :href="bodyHref"
        @click.left.exact="openBody"
      >
        <div class="kb-list-item__title-line">
          <span class="kb-list-item__title">{{ name }}</span>
          <slot name="title-extra"></slot>
        </div>
        <div v-if="tokenText || badgeText || meta" class="kb-list-item__details">
          <span v-if="tokenText" class="kb-list-item__tokens">
            (<span class="kb-list-item__tokens-full">{{ tokenText }}</span
            ><span class="kb-list-item__tokens-compact">{{ compactTokenText }}</span>)
          </span>
          <span v-if="meta" class="muted kb-list-item__meta">{{ meta }}</span>
          <span v-if="badgeText" class="badge kb-list-item__version" :title="badgeText">
            {{ badgeText }}
          </span>
        </div>
        <slot name="meta"></slot>
      </component>

      <ImageThumbnail
        class="kb-list-item__thumbnail"
        :image="image"
        :label="name"
        :size="40"
        :hideWithoutImage="true"
      />
      <slot name="trailing"></slot>
    </div>

    <div v-if="slots.secondary" class="kb-list-item__secondary">
      <slot name="secondary"></slot>
    </div>
  </component>
</template>

<script setup lang="ts">
import { computed, useSlots, type Component } from 'vue';
import ImageThumbnail from '@/components/ImageThumbnail.vue';
import type { ImageAsset } from '@/types/api';
import { formatEstimatedTokens, formatEstimatedTokensCompact } from '@/utils/tokens';

const props = withDefaults(
  defineProps<{
    name: string;
    image?: ImageAsset | null;
    meta?: string;
    version?: string | null;
    tokenCount?: number | string | null;
    bodyHref?: string;
    disabled?: boolean;
    as?: 'div' | 'label' | Component;
  }>(),
  {
    image: null,
    meta: '',
    version: '',
    tokenCount: null,
    disabled: false,
    as: 'div',
  }
);

const emit = defineEmits<{
  (e: 'open'): void;
}>();

const slots = useSlots();
const hasControls = computed(() => Boolean(slots.leading || slots.actions));
const badgeText = computed(() => {
  const text = String(props.version || '').trim();
  if (!text) return '';
  if (/^v\d+/i.test(text)) return text;
  if (/^\d+$/.test(text)) return `v${text}`;
  return text;
});
const tokenText = computed(() => {
  if (props.tokenCount === null || props.tokenCount === undefined || props.tokenCount === '') return '';
  return formatEstimatedTokens(props.tokenCount);
});
const compactTokenText = computed(() => {
  if (props.tokenCount === null || props.tokenCount === undefined || props.tokenCount === '') return '';
  return formatEstimatedTokensCompact(props.tokenCount);
});

function openBody(event: MouseEvent) {
  if (!props.bodyHref) return;
  event.preventDefault();
  emit('open');
}
</script>

<style scoped>
.kb-list-item {
  display: grid;
  grid-template-columns: minmax(0, 1fr);
  align-items: stretch;
  gap: 8px;
  padding: 10px;
}

.kb-list-item.disabled {
  opacity: 0.6;
}

.kb-list-item__controls {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  min-width: 0;
}

.kb-list-item__content-row {
  display: flex;
  align-items: flex-start;
  gap: 8px;
  min-width: 0;
}

.kb-list-item__body {
  flex: 1 1 auto;
  min-width: 0;
}

.kb-list-item__title-line {
  display: flex;
  align-items: baseline;
  gap: 5px;
  min-width: 0;
}

.kb-list-item__details {
  display: flex;
  align-items: baseline;
  gap: 5px;
  min-width: 0;
  margin-top: 2px;
  overflow: hidden;
}

.kb-list-item__thumbnail {
  flex: 0 0 auto;
}

a.kb-list-item__body:hover {
  text-decoration: none;
}

a.kb-list-item__body:hover .kb-list-item__title,
.catalog-row:hover .kb-list-item__title {
  text-decoration: underline;
}

a.kb-list-item__body:focus-visible {
  outline: 2px solid var(--color-focus);
  outline-offset: 2px;
  border-radius: 6px;
}

.kb-list-item__title-line,
.kb-list-item__title,
.kb-list-item__meta {
  min-width: 0;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.kb-list-item__title {
  display: block;
  font-weight: 600;
}

.kb-list-item__tokens {
  flex: 0 0 auto;
  color: var(--color-text-muted);
  font-size: 0.82rem;
  font-weight: 400;
  white-space: nowrap;
}

.kb-list-item__tokens-full {
  display: none;
}

.kb-list-item__tokens-compact {
  display: inline;
}

.kb-list-item__version {
  flex: 0 1 auto;
  min-width: 0;
  margin-left: auto;
  overflow: hidden;
  text-overflow: ellipsis;
  white-space: nowrap;
}

.kb-list-item__meta {
  flex: 1 1 auto;
  font-size: 0.9rem;
}

.kb-list-item__actions {
  display: flex;
  margin-left: auto;
  align-items: center;
  justify-content: flex-end;
  gap: 6px;
  min-width: 0;
}

@media (min-width: 720px) {
  .kb-list-item__tokens-full {
    display: inline;
  }

  .kb-list-item__tokens-compact {
    display: none;
  }
}

@container (max-width: 559px) {
  .kb-list-item__tokens-full {
    display: none;
  }

  .kb-list-item__tokens-compact {
    display: inline;
  }
}

@container (min-width: 560px) {
  .kb-list-item__tokens-full {
    display: inline;
  }

  .kb-list-item__tokens-compact {
    display: none;
  }

  .kb-list-item--with-controls {
    grid-template-columns: auto minmax(0, 1fr) auto auto;
    align-items: center;
  }

  .kb-list-item--with-controls .kb-list-item__controls {
    display: contents;
  }

  .kb-list-item--with-controls .kb-list-item__controls :slotted(:first-child) {
    grid-column: 1;
    grid-row: 1;
    align-self: center;
  }

  .kb-list-item--with-controls .kb-list-item__content-row {
    grid-column: 2;
    grid-row: 1;
    align-items: center;
  }

  .kb-list-item--with-controls .kb-list-item__actions {
    grid-column: 3;
    grid-row: 1;
    align-self: center;
  }

  .kb-list-item--with-controls .kb-list-item__secondary {
    grid-column: 4;
    grid-row: 1;
    align-self: center;
  }
}
</style>
