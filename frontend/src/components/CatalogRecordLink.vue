<template>
  <a :href="href" @click.left.exact.prevent="openRecord"><slot /></a>
</template>

<script setup lang="ts">
import { createRecordset } from '@/features/catalogs/model/recordsets';
import { useStackNavigation } from '@/features/stack/useStackNavigation';

const props = defineProps<{
  href: string;
  records: { id: number }[];
}>();

const stackNav = useStackNavigation();

function openRecord() {
  const recordsetKey = createRecordset(props.records.map((record) => record.id));
  stackNav.open({ path: props.href, query: { recordsetKey } });
}
</script>
