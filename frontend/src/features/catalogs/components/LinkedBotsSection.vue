<template>
  <section class="stack">
    <strong>{{ translate('Linked bots') }}<span v-if="bots?.length"> ({{ bots.length }})</span></strong>
    <div v-if="isLoading" class="muted" role="status">{{ translate('Loading…') }}</div>
    <div v-else-if="isError" class="error-text" role="alert">{{ translate('Failed to load bots.') }}</div>
    <div v-else-if="bots?.length" class="list">
      <CatalogRecordLink
        v-for="bot in bots"
        :key="bot.id"
        :href="`/catalogs/bots/${bot.id}`"
        :records="bots"
        class="row catalog-row"
      >
        <div class="catalog-row__main">
          <div class="catalog-row__title">{{ bot.name }}</div>
          <template v-for="link in bot.links" :key="link.kind">
            <div v-if="link.kind !== 'direct' || bot.links.length > 1 || !link.enabled" class="catalog-row__subtitle">
              {{ linkLabels[link.kind] }}<span v-if="!link.enabled"> · {{ translate('Off by default') }}</span>
            </div>
          </template>
        </div>
        <ImageThumbnail :image="bot.image" :label="bot.name" :size="36" hide-without-image />
        <span class="catalog-row__chevron" aria-hidden="true">›</span>
      </CatalogRecordLink>
    </div>
    <div v-else class="muted">{{ translate('No bots linked.') }}</div>
  </section>
</template>

<script setup lang="ts">
import { useQuery } from '@tanstack/vue-query';
import { computed } from 'vue';

import CatalogRecordLink from '@/components/CatalogRecordLink.vue';
import ImageThumbnail from '@/components/ImageThumbnail.vue';
import { fetchLinkedBots, type BotLinkTarget } from '@/features/catalogs/model/linkedBots';
import { serverStateKeys } from '@/features/serverState/queryClient';
import { translate } from '@/i18n';

const props = defineProps<{ target: BotLinkTarget; targetId: number | undefined }>();

const linkLabels = computed(() => ({
  direct: translate(props.target === 'knowledge_block' ? 'Knowledge Block' : 'Tool'),
  personal: translate('Personal addition'),
  compaction: translate('Context compaction'),
}));

const { data: bots, isLoading, isError } = useQuery({
  queryKey: computed(() => serverStateKeys.collection('bots', 'linked', { target: props.target, id: props.targetId })),
  queryFn: ({ signal }) => props.targetId ? fetchLinkedBots(props.target, props.targetId, signal) : [],
});
</script>
