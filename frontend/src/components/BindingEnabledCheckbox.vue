<template>
  <label class="binding-checkbox" :title="marker || label">
    <input
      type="checkbox"
      :checked="checked"
      :disabled="disabled"
      :aria-label="label"
      :aria-description="marker"
      @change="emit('toggle', ($event.target as HTMLInputElement).checked)"
    />
    <span v-if="marker" aria-hidden="true">*</span>
  </label>
</template>

<script setup lang="ts">
defineProps<{ checked: boolean; disabled?: boolean; label: string; marker?: string }>();
const emit = defineEmits<{ toggle: [enabled: boolean] }>();
</script>

<style scoped>
.binding-checkbox {
  display: inline-flex;
  align-items: center;
  gap: 3px;
}

.binding-checkbox input {
  width: 18px;
  height: 18px;
  margin: 0;
}
</style>
