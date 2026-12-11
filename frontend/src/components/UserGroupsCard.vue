<template>
  <section class="card stack user-groups">
    <h3>My groups</h3>
    <p v-if="groupsPending" class="muted">Loading…</p>
    <div v-else-if="groupsError" class="flex">
      <span class="error-text">Failed to load groups.</span>
      <button type="button" @click="reloadGroups()">Retry</button>
    </div>
    <p v-else-if="!groups?.length" class="muted">You are not a member of any groups.</p>
    <div v-for="group in groupsError ? [] : groups" :key="group.id" class="group-row">
      <button
        type="button"
        class="group-toggle"
        :aria-expanded="selectedId === group.id"
        @click="selectedId = selectedId === group.id ? null : group.id"
      >
        <span aria-hidden="true">{{ selectedId === group.id ? '▾' : '▸' }}</span>
        <span data-i18n-ignore>{{ group.name }}</span>
      </button>
      <div v-if="selectedId === group.id" class="stack group-resources">
        <p v-if="resourcesPending" class="muted">Loading…</p>
        <div v-else-if="resourcesError" class="flex">
          <span class="error-text">Failed to load group resources.</span>
          <button type="button" @click="reloadResources()">Retry</button>
        </div>
        <template v-else-if="resources">
          <section v-for="direction in directions" :key="direction.key">
            <h4>{{ direction.title }}</h4>
            <p v-if="!resources[direction.key].length" class="muted">{{ direction.empty }}</p>
            <ul v-else>
              <li v-for="item in resources[direction.key]" :key="`${item.type}:${item.id}`">
                <a :href="resourcePath(item)" data-i18n-ignore @click.left.exact.prevent="stackNav.open(resourcePath(item))">{{ item.name }}</a>
                <span class="badge">{{ resourceTypes[item.type].label }}</span>
              </li>
            </ul>
          </section>
        </template>
      </div>
    </div>
  </section>
</template>

<script setup lang="ts">
import { computed, ref } from 'vue';
import { useQuery } from '@tanstack/vue-query';
import { api } from '@/api/client';
import { serverStateKeys } from '@/features/serverState/queryClient';
import { useStackNavigation } from '@/features/stack/useStackNavigation';
import type { Group } from '@/types/api';

const resourceTypes = {
  bot: { label: 'Bot', path: '/catalogs/bots' },
  chat: { label: 'Chat', path: '/chats' },
  knowledge_block: { label: 'Knowledge Block', path: '/catalogs/knowledge-blocks' },
  llm_configuration: { label: 'LLM Configuration', path: '/catalogs/llm-configurations' },
  tool_instance: { label: 'Tool', path: '/catalogs/tools' },
};
const directions = [
  { key: 'shared_by_me', title: 'Shared by me', empty: 'You haven’t shared any resources with this group.' },
  { key: 'shared_with_me', title: 'Shared with me', empty: 'No resources have been shared with you through this group.' },
] as const;

type Resource = { id: number; name: string; type: keyof typeof resourceTypes };
type GroupResources = Record<(typeof directions)[number]['key'], Resource[]>;
const resourcePath = (item: Resource) => `${resourceTypes[item.type].path}/${item.id}`;
const stackNav = useStackNavigation();
const selectedId = ref<number | null>(null);

const { data: groups, isPending: groupsPending, isError: groupsError, refetch: reloadGroups } = useQuery({
  queryKey: serverStateKeys.reference('user-groups', 'share-picker'),
  queryFn: async ({ signal }) => (await api.get<{ groups: Group[] }>('/api/bff/me/groups', { signal })).groups,
});
const { data: resources, isPending: resourcesPending, isError: resourcesError, refetch: reloadResources } = useQuery({
  queryKey: computed(() => serverStateKeys.detail('group-resources', selectedId.value ?? 'none')),
  enabled: computed(() => groups.value?.some(group => group.id === selectedId.value) === true),
  queryFn: ({ queryKey, signal }) => api.get<GroupResources>(`/api/bff/me/groups/${queryKey[3]}/resources`, { signal }),
});
</script>

<style scoped>
.user-groups :is(h3, h4, p, ul) { margin: 0; }
.group-toggle { display: flex; align-items: baseline; gap: 0.5rem; text-align: start; }
.group-row { overflow-wrap: anywhere; }
.group-resources { margin: 0.75rem 0 0 1rem; }
.group-resources ul { padding-inline-start: 1.25rem; }
.group-resources .badge { margin-inline-start: 0.4rem; }
</style>
